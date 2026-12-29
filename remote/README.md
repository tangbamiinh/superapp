# SuperApp remote workspace backend

This directory contains the production Go agent, control Lambda, container image, and deployment scripts for the MicroVM workspace feature.

See [`../docs/remote-workspace.md`](../docs/remote-workspace.md) for architecture, API, deployment, app configuration, tests, and known limits.

Quick deploy order:

```
python3 remote/deploy/setup_base.py
python3 remote/deploy/build_image.py --wait
python3 remote/deploy/deploy_control.py
```

Tear down with `python3 remote/deploy/cleanup.py`.
