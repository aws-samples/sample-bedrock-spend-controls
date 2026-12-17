#!/bin/bash
# Entrypoint used by the AWS Lambda Web Adapter (and for local dev).
# The adapter forwards buffered Lambda Function URL requests to this
# uvicorn server.
#
# Lambda layers unpack to /opt/python, which the managed Python runtime
# adds to sys.path only for native Python handlers. This uvicorn child
# process is started by the Web Adapter, so the shared quota-periods
# layer must be added to PYTHONPATH explicitly.
export PYTHONPATH="/opt/python${PYTHONPATH:+:$PYTHONPATH}"
#
# Loopback only: the Web Adapter reaches the app on 127.0.0.1, and a local
# dev run must not put the broker and admin API on the LAN. GATEWAY_HOST
# overrides it deliberately (for example inside a container whose port is
# published to 127.0.0.1 only).
exec python -m uvicorn app.main:app --host "${GATEWAY_HOST:-127.0.0.1}" --port "${PORT:-8080}"
