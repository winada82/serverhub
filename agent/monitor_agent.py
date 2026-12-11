#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
ServerHub 监控 Agent —— 跑在你的服务器上, 给 iOS App 提供:
  GET  /api/v1/metrics            监控数据
  GET  /api/v1/services           服务列表 (systemd / docker)
  POST /api/v1/exec               执行命令 {"command": "..."}
  POST /api/v1/services/action    服务操作 {"name": "...", "action": "start|stop|restart"}
内置告警监听线程: 按 /opt/serverhub/alerts.json 的阈值定期检查, 超限通过 Bark 推送。

可选环境变量:
    SERVERHUB_TOKEN   访问令牌 (与 App 设置里填的一致, 留空则不校验)
    SERVERHUB_PORT    监听端口, 默认 9800
    SERVERHUB_BIND    监听地址, 默认 0.0.0.0 (生产建议 127.0.0.1, 由 nginx 反代)
"""
import json
import os
import shutil
import subprocess
import threading
import time
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

try:
    import psutil
except ImportError:
    raise SystemExit("缺少依赖, 请先执行: pip install psutil")

TOKEN = os.environ.get("SERVERHUB_TOKEN", "")
PORT = int(os.environ.get("SERVERHUB_PORT", "9800"))
BIND = os.environ.get("SERVERHUB_BIND", "0.0.0.0")
BASE_DIR = os.path.dirname(os.path.abspath(__file__))
SERVICES_FILE = os.path.join(BASE_DIR, "services.json")
ALERTS_FILE = os.path.join(BASE_DIR, "alerts.json")

_last_net = {"t": 0.0, "io": None}


# ---------------------------------------------------------------- 采集

def read_fans():
    fans = []
    if not shutil.which("sensors"):
        return fans
    try:
        data = json.loads(subprocess.check_output(["sensors", "-j"], text=True, timeout=5))
        for chip, entries in data.items():
            if not isinstance(entries, dict):
                continue
            for key, val in entries.items():
                if isinstance(val, dict) and key.lower().startswith("fan"):
                    rpm = val.get("input")
                    if rpm is not None:
                        try:
                            fans.append({"name": "%s %s" % (chip, key), "rpm": round(float(rpm))})
                        except (TypeError, ValueError):
                            pass
    except Exception:
        pass
    return fans


def _to_float(text):
    try:
        return float(text)
    except (TypeError, ValueError):
        return None


def read_gpus():
    gpus = []
    if not shutil.which("nvidia-smi"):
        return gpus
    query = "name,utilization.gpu,temperature.gpu,memory.used,memory.total,fan.speed"
    try:
        out = subprocess.check_output(
            ["nvidia-smi", "--query-gpu=" + query, "--format=csv,noheader,nounits"],
            text=True, timeout=5)
        for line in out.strip().splitlines():
            parts = [p.strip() for p in line.split(",")]
            if len(parts) < 6:
                continue
            name, util, temp, mem_used, mem_total, fan = parts[:6]
            mu, mt = _to_float(mem_used), _to_float(mem_total)
            gpus.append({
                "name": name,
                "utilization": _to_float(util),
                "tempC": _to_float(temp),
                "memUsed": int(mu * 1024 * 1024) if mu is not None else None,
                "memTotal": int(mt * 1024 * 1024) if mt is not None else None,
                "fanPct": _to_float(fan),
            })
    except Exception:
        pass
    return gpus


def read_cpu_temp():
    try:
        temps = psutil.sensors_temperatures()
        if not temps:
            return None
        best = None
        for entries in temps.values():
            for entry in entries:
                if entry.current and entry.current > 0:
                    if best is None or entry.current > best:
                        best = entry.current
        return round(best, 1) if best is not None else None
    except Exception:
        return None


def read_network():
    global _last_net
    result = {"rxBytesPerSec": None, "txBytesPerSec": None}
    io_now = psutil.net_io_counters()
    now = time.time()
    if _last_net["io"] is not None:
        dt = now - _last_net["t"]
        if dt > 0.1:
            result["rxBytesPerSec"] = round((io_now.bytes_recv - _last_net["io"].bytes_recv) / dt, 1)
            result["txBytesPerSec"] = round((io_now.bytes_sent - _last_net["io"].bytes_sent) / dt, 1)
    _last_net = {"t": now, "io": io_now}
    return result


def build_metrics():
    try:
        load = list(psutil.getloadavg())
    except (AttributeError, OSError):
        load = None

    mem = psutil.virtual_memory()
    swap = psutil.swap_memory()

    disks = []
    for part in psutil.disk_partitions():
        if not part.device.startswith("/dev/"):
            continue
        if part.mountpoint.startswith("/snap"):
            continue
        try:
            usage = psutil.disk_usage(part.mountpoint)
        except Exception:
            continue
        disks.append({
            "name": part.device,
            "mount": part.mountpoint,
            "total": usage.total,
            "used": usage.used,
            "tempC": None,
        })

    return {
        "timestamp": time.time(),
        "hostname": os.uname().nodename,
        "uptime": round(time.time() - psutil.boot_time()),
        "cpu": {
            "usage": round(psutil.cpu_percent(interval=0.3), 1),
            "tempC": read_cpu_temp(),
            "load": load,
            "cores": psutil.cpu_count(),
        },
        "memory": {
            "total": mem.total,
            "used": mem.used,
            "swapTotal": swap.total,
            "swapUsed": swap.used,
        },
        "gpus": read_gpus(),
        "fans": read_fans(),
        "disks": disks,
        "network": read_network(),
    }


# ---------------------------------------------------------------- 服务管理

def list_services():
    try:
        with open(SERVICES_FILE, encoding="utf-8") as f:
            items = json.load(f)
    except Exception:
        items = []
    out = []
    for it in items:
        name = it.get("name", "")
        typ = it.get("type", "systemd")
        status = "unknown"
        enabled = ""
        try:
            if typ == "docker":
                status = subprocess.check_output(
                    ["docker", "inspect", "-f", "{{.State.Status}}", name],
                    text=True, timeout=8).strip()
            else:
                status = subprocess.check_output(
                    ["systemctl", "is-active", name], text=True, timeout=8).strip()
                try:
                    enabled = subprocess.check_output(
                        ["systemctl", "is-enabled", name], text=True, timeout=8).strip()
                except Exception:
                    enabled = ""
        except subprocess.CalledProcessError as e:
            status = (e.output or "").strip() or "unknown"
        except Exception:
            status = "unknown"
        out.append({"name": name, "type": typ, "label": it.get("label", ""),
                    "status": status, "enabled": enabled})
    return out


def run_service_action(name, action):
    typ = "systemd"
    try:
        with open(SERVICES_FILE, encoding="utf-8") as f:
            for it in json.load(f):
                if it.get("name") == name:
                    typ = it.get("type", "systemd")
    except Exception:
        pass
    cmd = (["docker"] if typ == "docker" else ["systemctl"]) + [action, name]
    try:
        subprocess.run(cmd, capture_output=True, text=True, timeout=90, check=True)
        return True, "ok"
    except subprocess.CalledProcessError as e:
        return False, (e.stderr or e.stdout or "").strip()
    except Exception as e:
        return False, str(e)


# ---------------------------------------------------------------- 告警监听

def send_bark(bark_url, title, body):
    if not bark_url:
        return
    try:
        req = urllib.request.Request(
            bark_url,
            data=json.dumps({"title": title, "body": body, "group": "serverhub"}).encode(),
            headers={"Content-Type": "application/json"})
        urllib.request.urlopen(req, timeout=10)
    except Exception:
        pass


def alert_watcher():
    last_sent = {}
    while True:
        try:
            with open(ALERTS_FILE, encoding="utf-8") as f:
                cfg = json.load(f)
        except Exception:
            cfg = {}
        interval = float(cfg.get("interval", 30))
        time.sleep(max(interval, 10))
        try:
            checks = []
            cpu = psutil.cpu_percent(interval=1)
            if cpu >= float(cfg.get("cpu", 90)):
                checks.append(("cpu", "CPU 超阈值", "使用率 %.0f%% (阈值 %.0f%%)" % (cpu, float(cfg.get("cpu", 90)))))
            mem = psutil.virtual_memory()
            if mem.percent >= float(cfg.get("mem", 90)):
                checks.append(("mem", "内存超阈值", "使用率 %.0f%% (阈值 %.0f%%)" % (mem.percent, float(cfg.get("mem", 90)))))
            gpu_max = max([g["tempC"] for g in read_gpus() if g.get("tempC") is not None] or [None])
            if gpu_max is not None and gpu_max >= float(cfg.get("gpuTemp", 85)):
                checks.append(("gputemp", "显卡温度超阈值", "最高 %.0f°C (阈值 %.0f°C)" % (gpu_max, float(cfg.get("gpuTemp", 85)))))
            usage = psutil.disk_usage("/")
            disk_pct = usage.used / usage.total * 100
            if disk_pct >= float(cfg.get("disk", 90)):
                checks.append(("disk", "磁盘超阈值", "根分区 %.0f%% (阈值 %.0f%%)" % (disk_pct, float(cfg.get("disk", 90)))))

            now = time.time()
            for key, title, body in checks:
                if now - last_sent.get(key, 0) > 1800:
                    last_sent[key] = now
                    send_bark(cfg.get("bark", ""), title, body + " @ " + os.uname().nodename)
        except Exception:
            pass


# ---------------------------------------------------------------- HTTP

class Handler(BaseHTTPRequestHandler):

    def _auth(self):
        return (not TOKEN) or self.headers.get("Authorization") == "Bearer " + TOKEN

    def _json(self, obj, code=200):
        body = json.dumps(obj).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _read_body(self):
        length = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(length) if length else b"{}"
        try:
            return json.loads(raw)
        except Exception:
            return {}

    def do_GET(self):
        path = self.path.split("?")[0]
        if not self._auth():
            self._json({"error": "unauthorized"}, 401)
            return
        if path == "/api/v1/metrics":
            self._json(build_metrics())
        elif path == "/api/v1/services":
            self._json({"services": list_services()})
        else:
            self.send_error(404)

    def do_POST(self):
        path = self.path.split("?")[0]
        if not self._auth():
            self._json({"error": "unauthorized"}, 401)
            return
        body = self._read_body()
        if path == "/api/v1/exec":
            cmd = str(body.get("command", ""))
            try:
                p = subprocess.run(cmd, shell=True, capture_output=True, text=True, timeout=60)
                self._json({"stdout": p.stdout, "stderr": p.stderr, "code": p.returncode})
            except subprocess.TimeoutExpired:
                self._json({"stdout": "", "stderr": "timeout (60s)", "code": -1})
        elif path == "/api/v1/services/action":
            name = str(body.get("name", ""))
            action = str(body.get("action", ""))
            ok, msg = run_service_action(name, action)
            self._json({"ok": ok, "message": msg, "services": list_services()})
        else:
            self.send_error(404)

    def log_message(self, fmt, *args):
        pass


def main():
    server = ThreadingHTTPServer((BIND, PORT), Handler)
    print("ServerHub Agent: http://%s:%d" % (BIND, PORT))
    threading.Thread(target=alert_watcher, daemon=True).start()
    print("Alert watcher started.")
    server.serve_forever()


if __name__ == "__main__":
    main()