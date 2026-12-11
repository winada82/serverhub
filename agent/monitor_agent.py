#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
ServerHub 监控 Agent —— 跑在你的服务器上, 给 iOS App 提供监控数据。

用法:
    pip install psutil
    python3 monitor_agent.py

可选环境变量:
    SERVERHUB_TOKEN   访问令牌 (与 App 设置里填的一致, 留空则不校验)
    SERVERHUB_PORT    监听端口, 默认 9800

可选依赖 (没有也不影响运行, 只是对应字段为空):
    lm-sensors   风扇转速   (Debian/Ubuntu: apt install lm-sensors && sensors-detect)
    nvidia-smi   NVIDIA 显卡 (装好显卡驱动就有)
"""
import json
import os
import shutil
import subprocess
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

try:
    import psutil
except ImportError:
    raise SystemExit("缺少依赖, 请先执行: pip install psutil")

TOKEN = os.environ.get("SERVERHUB_TOKEN", "")
PORT = int(os.environ.get("SERVERHUB_PORT", "9800"))
BIND = os.environ.get("SERVERHUB_BIND", "0.0.0.0")

_last_net = {"t": 0.0, "io": None}


def read_fans():
    """通过 lm-sensors 读取风扇转速"""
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
    """通过 nvidia-smi 读取 NVIDIA 显卡信息"""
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


class Handler(BaseHTTPRequestHandler):

    def do_GET(self):
        if self.path.split("?")[0] != "/api/v1/metrics":
            self.send_error(404)
            return
        if TOKEN and self.headers.get("Authorization") != "Bearer " + TOKEN:
            self.send_error(401)
            return
        body = json.dumps(build_metrics()).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, fmt, *args):
        pass


def main():
    server = ThreadingHTTPServer((BIND, PORT), Handler)
    print("ServerHub Agent 已启动: http://0.0.0.0:%d/api/v1/metrics" % PORT)
    if TOKEN:
        print("Token 校验: 开启")
    else:
        print("Token 校验: 关闭 (建议设置 SERVERHUB_TOKEN)")
    server.serve_forever()


if __name__ == "__main__":
    main()
