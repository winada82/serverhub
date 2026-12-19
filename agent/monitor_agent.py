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
import glob
import json
import os
import re
import shutil
import socket
import ssl
import subprocess
import threading
import time
import urllib.error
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

_ipmi_fans_cache = {"t": 0.0, "fans": None}
_ipmi_fans_lock = threading.Lock()


def _read_ipmi_fans():
    """机箱风扇 (服务器 BMC/IPMI, 如 Dell iDRAC); ipmitool 较慢, 缓存 30 秒"""
    now = time.time()
    with _ipmi_fans_lock:
        if _ipmi_fans_cache["fans"] is not None and now - _ipmi_fans_cache["t"] < 30:
            return _ipmi_fans_cache["fans"]
        fans = []
        try:
            if os.path.exists("/dev/ipmi0") and shutil.which("ipmitool"):
                out = subprocess.check_output(
                    ["ipmitool", "sdr", "type", "Fan"], text=True, timeout=8)
                for line in out.splitlines():
                    parts = [p.strip() for p in line.split("|")]
                    if len(parts) >= 5 and "RPM" in parts[4]:
                        try:
                            rpm = int(float(parts[4].split()[0]))
                        except ValueError:
                            continue
                        fans.append({"name": "机箱 %s" % parts[0], "rpm": rpm})
        except Exception:
            fans = []
        _ipmi_fans_cache["t"] = now
        _ipmi_fans_cache["fans"] = fans
        return fans


def read_fans():
    fans = _read_ipmi_fans()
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

            try:
                for cert in read_certs().get("certs", []):
                    days = cert.get("daysLeft")
                    if days is not None and days <= 15:
                        checks.append(("cert:" + str(cert.get("name")), "证书即将到期",
                                       "%s 还有 %d 天到期" % (cert.get("name"), days)))
            except Exception:
                pass
            try:
                for disk in read_smart().get("disks", []):
                    if disk.get("healthOK") is False:
                        checks.append(("smart:" + str(disk.get("dev")), "磁盘健康告警",
                                       "%s (%s) SMART 报告失败" % (disk.get("dev"), disk.get("model") or "")))
                    life = disk.get("lifeUsedPct")
                    if life is not None and life >= 90:
                        checks.append(("smartlife:" + str(disk.get("dev")), "磁盘寿命将尽",
                                       "%s 寿命已用 %d%%" % (disk.get("dev"), life)))
                    realloc = disk.get("reallocated")
                    if realloc:
                        checks.append(("smartrealloc:" + str(disk.get("dev")), "磁盘重映射扇区",
                                       "%s 重映射扇区 %d 个" % (disk.get("dev"), realloc)))
            except Exception:
                pass

            now = time.time()
            for key, title, body in checks:
                cooldown = 86400 if key.startswith(("cert", "smart")) else 1800
                if now - last_sent.get(key, 0) > cooldown:
                    last_sent[key] = now
                    send_bark(cfg.get("bark", ""), title, body + " @ " + os.uname().nodename)
        except Exception:
            pass


# ---------------------------------------------------------------- 持久 bash 会话

class BashSession:
    """持久 bash 会话: cd / export 等命令在多条命令之间保持生效"""

    def __init__(self):
        self.proc = None
        self.lock = threading.Lock()
        self.seq = 0
        self._start()

    def _start(self):
        try:
            self.proc = subprocess.Popen(
                ["bash", "--norc"],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                bufsize=1,
                cwd="/root",
            )
        except Exception:
            self.proc = None

    def run(self, cmd, timeout=60):
        with self.lock:
            for attempt in range(2):
                if self.proc is None or self.proc.poll() is not None:
                    self._start()
                    if self.proc is None:
                        return {"stdout": "", "stderr": "bash session unavailable", "code": -1}
                self.seq += 1
                marker = "__SHUB_%d__" % self.seq
                try:
                    self.proc.stdin.write("%s; echo %s$?; pwd\n" % (cmd, marker))
                    self.proc.stdin.flush()
                    lines = []
                    code = -1
                    deadline = time.time() + timeout
                    while time.time() < deadline:
                        line = self.proc.stdout.readline()
                        if not line:
                            break
                        line = line.rstrip("\n")
                        if line.startswith(marker):
                            suffix = line[len(marker):].strip()
                            code = int(suffix) if suffix.lstrip("-").isdigit() else -1
                            break
                        lines.append(line)
                    else:
                        return {"stdout": "\n".join(lines), "stderr": "timeout (%ds)" % timeout, "code": -1}
                    # marker 之后的一行是 pwd 输出 (当前工作目录)
                    cwd = ""
                    nxt = self.proc.stdout.readline()
                    if nxt:
                        cand = nxt.strip()
                        if cand.startswith("/"):
                            cwd = cand
                    return {"stdout": "\n".join(lines), "stderr": "", "code": code, "cwd": cwd}
                except Exception as e:
                    if attempt == 0:
                        self._start()
                        continue
                    return {"stdout": "", "stderr": str(e), "code": -1}


BASH = BashSession()


# ---------------------------------------------------------------- AI 推理检测

AI_PATTERNS = {
    "llama.cpp": ["llama-server", "llama-cli", "llama.cpp", "llama_run", "llama-"],
    "sd.cpp": ["sd.cpp", "stable-diffusion.cpp", "sd-server"],
    "strata": ["strata"],
    "ollama": ["ollama"],
    "vllm": ["vllm"],
}


def _extract_model(args):
    import re
    m = re.search(r"(?:--model(?:-file|-path)?[= ]|-m[ =])(\S+)", args)
    if m:
        return m.group(1).strip("\"'")
    m = re.search(r"--hf[ =](\S+)", args)
    if m:
        return m.group(1)
    return ""


def _proc_name(pid):
    try:
        with open("/proc/%d/comm" % pid, encoding="utf-8", errors="replace") as f:
            return f.read().strip()
    except Exception:
        return ""


def _resolve_model(pid):
    """从进程 cmdline 解析模型名称 (模型文件 / pack / config 路径)"""
    import re
    try:
        with open("/proc/%d/cmdline" % pid, "rb") as f:
            args = f.read().decode("utf-8", "replace").replace("\0", " ").strip()
    except Exception:
        return ""
    m = _extract_model(args)
    if m:
        return m
    for pat in (r"--pack[ =](\S+)", r"--config[ =](\S+)", r"--native[ =](\S+)",
                r"--model[ =](\S+)", r"-m[ =](\S+)", r"--mmproj[ =](\S+)"):
        m = re.search(pat, args)
        if m:
            path = m.group(1).strip("\"'").rstrip("/")
            base = path.rsplit("/", 1)[-1]
            for ext in (".json", ".yaml", ".yml"):
                if base.endswith(ext):
                    base = base[: -len(ext)]
            if base:
                return base
    return ""


def read_ai():
    """检测 AI 推理进程 (llama.cpp / sd.cpp / strata / ollama / vllm) 及显存占用"""
    procs = []
    try:
        ps = subprocess.check_output(["ps", "-eo", "pid,args"], text=True, timeout=8)
    except Exception:
        ps = ""
    for line in ps.splitlines()[1:]:
        parts = line.strip().split(None, 1)
        if len(parts) < 2:
            continue
        pid_s, args = parts
        low = args.lower()
        if "grep" in low or "ps -eo" in low or "monitor_agent" in low:
            continue
        for typ, keys in AI_PATTERNS.items():
            if any(k in low for k in keys):
                procs.append({
                    "type": typ,
                    "pid": int(pid_s) if pid_s.isdigit() else 0,
                    "model": _extract_model(args),
                    "cmd": args[:160],
                })
                break
    # 显存: 按 pid 统计 compute 进程占用
    vram = {}
    try:
        q = subprocess.check_output(
            ["nvidia-smi", "--query-compute-apps=pid,used_memory", "--format=csv,noheader,nounits"],
            text=True, timeout=8)
        for line in q.strip().splitlines():
            cols = [x.strip() for x in line.split(",")]
            if len(cols) >= 2 and cols[0].isdigit():
                vram[int(cols[0])] = int(float(cols[1]))
    except Exception:
        pass
    for p in procs:
        p["vramMB"] = vram.get(p["pid"], 0)
    compute = []
    for pid_s, mb in vram.items():
        typ = ""
        model = ""
        for p in procs:
            if p["pid"] == pid_s:
                typ = p["type"]
                model = p["model"]
        if not model:
            model = _resolve_model(pid_s)
        compute.append({
            "pid": pid_s, "vramMB": mb, "type": typ,
            "model": model, "name": _proc_name(pid_s),
        })
    return {"processes": procs, "compute": compute}


def list_containers():
    try:
        out = subprocess.check_output(
            ["docker", "ps", "-a", "--format", "{{.Names}}\t{{.Image}}\t{{.Status}}\t{{.Ports}}"],
            text=True, timeout=10)
    except Exception:
        return []
    result = []
    for line in out.strip().splitlines():
        cols = line.split("\t")
        if len(cols) >= 3:
            result.append({
                "name": cols[0], "image": cols[1], "status": cols[2],
                "ports": cols[3] if len(cols) > 3 else "",
            })
    stats = _container_stats_cache.get()
    for item in result:
        s = stats.get(item["name"])
        if s:
            item.update(s)
    return result


# ---------------------------------------------------------------- 通用 TTL 缓存

class Cached:
    """TTL 缓存: ipmitool / smartctl 等慢命令每个周期只执行一次"""

    def __init__(self, ttl, fn):
        self.ttl = ttl
        self.fn = fn
        self._lock = threading.Lock()
        self._t = 0.0
        self._data = None

    def get(self):
        now = time.time()
        if self._data is not None and now - self._t < self.ttl:
            return self._data
        with self._lock:
            now = time.time()
            if self._data is not None and now - self._t < self.ttl:
                return self._data
            self._data = self.fn()
            self._t = time.time()
            return self._data


# ---------------------------------------------------------------- 硬件健康 (IPMI)

def _ipmi_ok():
    return os.path.exists("/dev/ipmi0") and shutil.which("ipmitool")


def _read_hardware_impl():
    result = {"available": False, "powerW": None, "temps": [], "psu": [], "updatedAt": time.time()}
    if not _ipmi_ok():
        return result
    try:
        out = subprocess.check_output(["ipmitool", "sdr"], text=True, timeout=20)
    except Exception:
        return result
    temps, power_w = [], None
    for line in out.splitlines():
        parts = [p.strip() for p in line.split("|")]
        if len(parts) < 2:
            continue
        name = parts[0]
        reading = ""
        for p in parts[1:]:
            if re.search(r"degrees C|Watts", p):
                reading = p
                break
        if not reading:
            continue
        m = re.search(r"([\d.]+)\s*degrees C", reading)
        if m:
            temps.append({"name": name, "c": float(m.group(1))})
            continue
        m = re.search(r"([\d.]+)\s*Watts", reading)
        if m:
            power_w = float(m.group(1))
    psu = []
    try:
        out2 = subprocess.check_output(["ipmitool", "sdr", "type", "Power Supply"],
                                       text=True, timeout=20)
        idx = 0
        for line in out2.splitlines():
            parts = [p.strip() for p in line.split("|")]
            if len(parts) < 5:
                continue
            name, status, reading = parts[0], parts[2], parts[4]
            if "Redundancy" in name:
                psu.append({"name": "电源冗余", "status": status, "reading": reading})
                continue
            idx += 1
            psu.append({"name": "电源 %d" % idx, "status": status, "reading": reading})
    except Exception:
        pass
    result["available"] = bool(temps or power_w is not None)
    result["powerW"] = power_w
    result["temps"] = temps
    result["psu"] = psu
    return result


_hardware_cache = Cached(60, _read_hardware_impl)


def read_hardware():
    return _hardware_cache.get()


def _read_sel_impl():
    events = []
    try:
        out = subprocess.check_output(["ipmitool", "sel", "list"], text=True, timeout=30)
        for line in out.strip().splitlines()[-40:]:
            events.append(line.strip())
    except Exception:
        pass
    return {"events": events}


_sel_cache = Cached(300, _read_sel_impl)


def read_sel():
    return _sel_cache.get()


def chassis_power(action):
    action = (action or "status").lower()
    if action not in ("status", "on", "off", "cycle", "reset"):
        return {"ok": False, "message": "未知操作: %s" % action}
    if not _ipmi_ok():
        return {"ok": False, "message": "IPMI 不可用"}
    try:
        out = subprocess.check_output(["ipmitool", "chassis", "power", action],
                                      text=True, timeout=20).strip()
        return {"ok": True, "message": out}
    except Exception as e:
        return {"ok": False, "message": str(e)}


# ---------------------------------------------------------------- 磁盘健康 (S.M.A.R.T.)

def _read_smart_impl():
    disks = []
    devs = []
    try:
        out = subprocess.check_output(["lsblk", "-dn", "-o", "NAME,TYPE"], text=True, timeout=5)
        for line in out.splitlines():
            cols = line.split()
            if len(cols) >= 2 and cols[1] == "disk" and cols[0].startswith(("sd", "nvme", "hd")):
                devs.append("/dev/" + cols[0])
    except Exception:
        pass
    for dev in devs:
        try:
            data = json.loads(subprocess.check_output(["smartctl", "-j", "-H", "-A", dev],
                                                      text=True, timeout=25))
        except Exception:
            continue
        item = {
            "dev": dev, "model": "", "serial": "", "healthOK": None,
            "tempC": None, "powerOnHours": None, "lifeUsedPct": None, "reallocated": None,
        }
        d = data.get("device") or {}
        item["model"] = str(d.get("model") or "").strip()
        item["serial"] = str(data.get("serial_number") or "").strip()
        st = data.get("smart_status") or {}
        if st.get("passed") is not None:
            item["healthOK"] = bool(st["passed"])
        t = data.get("temperature") or {}
        if t.get("current") is not None:
            item["tempC"] = t["current"]
        pot = data.get("power_on_time") or {}
        if pot.get("hours") is not None:
            item["powerOnHours"] = pot["hours"]
        nv = data.get("nvme_smart_health_information_log") or {}
        if nv.get("percentage_used") is not None:
            item["lifeUsedPct"] = nv["percentage_used"]
        if item["tempC"] is None and nv.get("temperature") is not None:
            item["tempC"] = nv["temperature"]
        for attr in ((data.get("ata_smart_attributes") or {}).get("table") or []):
            aname = str(attr.get("name") or "")
            raw = attr.get("raw") or {}
            val = raw.get("value")
            if "Reallocated" in aname and isinstance(val, (int, float)) and val > 0:
                item["reallocated"] = int(val)
        disks.append(item)
    return {"disks": disks, "updatedAt": time.time()}


_smart_cache = Cached(1800, _read_smart_impl)


def read_smart():
    return _smart_cache.get()


# ---------------------------------------------------------------- 证书到期

CERT_PATTERNS = [
    "/etc/nginx/ssl/**/*.cer",
    "/etc/nginx/ssl/**/*.crt",
    "/etc/letsencrypt/live/*/fullchain.pem",
    "/etc/letsencrypt-81/live/*/fullchain.pem",
]


def _read_certs_impl():
    import calendar
    certs = []
    seen = set()
    files = []
    for pat in CERT_PATTERNS:
        try:
            files.extend(glob.glob(pat, recursive=True))
        except Exception:
            pass
    for path in sorted(files):
        if path in seen:
            continue
        seen.add(path)
        try:
            out = subprocess.check_output(["openssl", "x509", "-enddate", "-noout", "-in", path],
                                          text=True, timeout=5)
            end = out.split("=", 1)[1].strip()
            end = re.sub(r"\s*(GMT|UTC|[+-]\d{4})\s*$", "", end)
            ts = calendar.timegm(time.strptime(end, "%b %d %H:%M:%S %Y"))
        except Exception:
            continue
        days = int((ts - time.time()) // 86400)
        certs.append({"name": os.path.basename(path), "path": path, "daysLeft": days})
    certs.sort(key=lambda c: c["daysLeft"])
    return {"certs": certs, "updatedAt": time.time()}


_certs_cache = Cached(6 * 3600, _read_certs_impl)


def read_certs():
    return _certs_cache.get()


# ---------------------------------------------------------------- 服务探活

PROBES_FILE = os.path.join(BASE_DIR, "probes.json")
_SSL_CTX = ssl.create_default_context()
_SSL_CTX.check_hostname = False
_SSL_CTX.verify_mode = ssl.CERT_NONE


def _read_probes_impl():
    try:
        with open(PROBES_FILE, encoding="utf-8") as f:
            targets = json.load(f)
    except Exception:
        targets = []
    results = []
    for t in targets:
        if not isinstance(t, dict):
            continue
        item = {"name": str(t.get("name", "")), "url": str(t.get("url", "")),
                "ok": False, "code": None, "ms": None, "error": ""}
        url = item["url"]
        if url:
            req = urllib.request.Request(url, headers={"User-Agent": "ServerHub/1.0"})
            t0 = time.time()
            try:
                resp = urllib.request.urlopen(req, timeout=8, context=_SSL_CTX)
                item["code"] = resp.status
                item["ok"] = resp.status < 500
            except urllib.error.HTTPError as e:
                item["code"] = e.code
                item["ok"] = e.code < 500
            except Exception as e:
                item["error"] = str(e)[:120]
            item["ms"] = int((time.time() - t0) * 1000)
        results.append(item)
    return {"probes": results, "updatedAt": time.time()}


_probes_cache = Cached(60, _read_probes_impl)


def read_probes():
    return _probes_cache.get()


# ---------------------------------------------------------------- 系统更新 / Top 进程

def _read_updates_impl():
    names = []
    try:
        out = subprocess.check_output(
            "apt list --upgradable 2>/dev/null | tail -n +2", shell=True, text=True, timeout=90)
        for line in out.splitlines():
            name = line.split("/")[0].strip()
            if name:
                names.append(name)
    except Exception:
        pass
    return {
        "count": len(names),
        "packages": names[:30],
        "rebootRequired": os.path.exists("/var/run/reboot-required"),
        "updatedAt": time.time(),
    }


_updates_cache = Cached(3600, _read_updates_impl)


def read_updates():
    return _updates_cache.get()


def _read_top_impl():
    procs = []
    try:
        for p in psutil.process_iter(["pid"]):
            try:
                p.cpu_percent(None)
            except Exception:
                pass
        time.sleep(0.6)
        for p in psutil.process_iter(["pid", "name", "memory_info"]):
            try:
                procs.append({
                    "pid": p.pid,
                    "name": str(p.info.get("name") or ""),
                    "cpu": round(p.cpu_percent(None) or 0.0, 1),
                    "memMB": round((p.info["memory_info"].rss or 0) / 1048576.0),
                })
            except Exception:
                pass
    except Exception:
        pass
    return {
        "cpu": sorted(procs, key=lambda x: -x["cpu"])[:10],
        "mem": sorted(procs, key=lambda x: -x["memMB"])[:10],
        "updatedAt": time.time(),
    }


_top_cache = Cached(10, _read_top_impl)


def read_top():
    return _top_cache.get()


# ---------------------------------------------------------------- 容器资源占用

def _read_container_stats_impl():
    stats = {}
    try:
        out = subprocess.check_output(
            ["docker", "stats", "--no-stream", "--format",
             "{{.Name}}\t{{.CPUPerc}}\t{{.MemPerc}}\t{{.NetIO}}"],
            text=True, timeout=20)
        for line in out.strip().splitlines():
            cols = line.split("\t")
            if len(cols) >= 4:
                stats[cols[0]] = {"cpu": cols[1], "memPerc": cols[2], "net": cols[3]}
    except Exception:
        pass
    return stats


_container_stats_cache = Cached(15, _read_container_stats_impl)


# ---------------------------------------------------------------- llama.cpp 模型详情

def _read_ai_props_impl():
    """llama-swap /v1/models: 列出配置的模型及载入状态"""
    req = urllib.request.Request("http://127.0.0.1:8092/v1/models")
    if TOKEN:
        req.add_header("Authorization", "Bearer " + TOKEN)
    try:
        resp = urllib.request.urlopen(req, timeout=5)
        data = json.loads(resp.read().decode("utf-8", "replace"))
    except Exception as e:
        return {"available": False, "models": [], "error": str(e)[:120]}
    models = []
    for m in (data.get("data") or []):
        if not isinstance(m, dict):
            continue
        st = (m.get("status") or {}).get("value") or ""
        models.append({"id": str(m.get("id") or ""), "loaded": st == "loaded"})
    return {"available": True, "models": models, "error": ""}

_ai_props_cache = Cached(30, _read_ai_props_impl)


def read_ai_props():
    return _ai_props_cache.get()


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
        if path == "/api/v1/ping":
            self._json({"ok": True, "hostname": socket.gethostname(),
                        "time": time.time(), "version": "1.2"})
        elif path == "/api/v1/metrics":
            self._json(build_metrics())
        elif path == "/api/v1/services":
            self._json({"services": list_services()})
        elif path == "/api/v1/ai":
            self._json(read_ai())
        elif path == "/api/v1/containers":
            self._json({"containers": list_containers()})
        elif path == "/api/v1/hardware":
            self._json(read_hardware())
        elif path == "/api/v1/sel":
            self._json(read_sel())
        elif path == "/api/v1/smart":
            self._json(read_smart())
        elif path == "/api/v1/certs":
            self._json(read_certs())
        elif path == "/api/v1/probes":
            self._json(read_probes())
        elif path == "/api/v1/updates":
            self._json(read_updates())
        elif path == "/api/v1/top":
            self._json(read_top())
        elif path == "/api/v1/ai_props":
            self._json(read_ai_props())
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
            self._json(BASH.run(cmd))
        elif path == "/api/v1/services/action":
            name = str(body.get("name", ""))
            action = str(body.get("action", ""))
            ok, msg = run_service_action(name, action)
            self._json({"ok": ok, "message": msg, "services": list_services()})
        elif path == "/api/v1/power":
            self._json(chassis_power(str(body.get("action", "status"))))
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