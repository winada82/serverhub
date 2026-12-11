#!/bin/bash
set -e
TOK=$(openssl rand -hex 8)
echo "TOKEN=$TOK"
sed -i "s|^#Environment=SERVERHUB_TOKEN=.*|Environment=SERVERHUB_TOKEN=$TOK|" /opt/serverhub/serverhub-agent.service
systemctl daemon-reload
systemctl enable --now serverhub-agent
sleep 2
echo "service: $(systemctl is-active serverhub-agent)"
ss -tlnp | grep 9800 || true
echo "--- fan check ---"
sensors -j | python3 -c "import json,sys; d=json.load(sys.stdin); print([(c,k,v.get(chr(105)+chr(110)+chr(112)+chr(117)+chr(116))) for c,e in d.items() if isinstance(e,dict) for k,v in e.items() if isinstance(v,dict) and k.lower().startswith('fan')])" || echo "no fan data"
echo "--- local api test ---"
curl -s -m 8 -H "Authorization: Bearer $TOK" http://127.0.0.1:9800/api/v1/metrics | head -c 600
echo