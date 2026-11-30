# k8s-poc

PoC of a production-like multi-master Kubernetes cluster (3 control planes,
Oracle Linux 9, Hyper-V) for the APIHUB 2.0 migration.

## Layout
- `inventory/`  hosts and variables (also used as the Kubespray inventory)
- `playbooks/`  `lb.yml` = HAProxy + keepalived (VIP)
- `roles/`      `haproxy`, `keepalived`
- `docs/`       PoC vs production differences

## Run (from WSL, venv active)
    source ~/k8s-lab/kubespray-venv/bin/activate
    cd ~/k8s-lab/k8s-poc
    ansible-playbook playbooks/lb.yml -K

## Kubespray
Not stored here. Cloned separately at `~/k8s-lab/kubespray`, pinned to tag
`v2.32.0`, run with `-i ~/k8s-lab/k8s-poc/inventory/hosts.yaml`.