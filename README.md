# k8s-ha-cluster

Build, test and upgrade a Kubernetes cluster (single master or multi-master HA) with
[Kubespray](https://github.com/kubernetes-sigs/kubespray), driven by a few config files.

- HA: 3 control-plane nodes with HAProxy + keepalived and a virtual IP in front of the API
- Cilium network plugin, etcd managed by kubeadm
- Inventory generated from `topologies/*.conf`; values in `config/settings.env`
- One-command cluster test (`scripts/cluster-test.sh`)

## Where to start

| I have | Read |
|---|---|
| Ready Oracle Linux VMs, HA cluster (3 masters + workers) | [docs/production-ha.md](docs/production-ha.md) |
| Ready Oracle Linux VMs, single node (1 master + 1 worker) | [docs/production-single.md](docs/production-single.md) |
| A Windows laptop with Hyper-V, HA lab (3 masters; VMs are created for you) | [docs/lab-ha.md](docs/lab-ha.md) |
| A Windows laptop with Hyper-V, small lab (1 master + 1 worker) | [docs/lab-single.md](docs/lab-single.md) |
| A running cluster: backup, certificates, drain, upgrade | [docs/operations.md](docs/operations.md) |
| A problem | [docs/troubleshooting.md](docs/troubleshooting.md) |

Also: [test checklist](docs/test-checklist.md), [lab test results](docs/test-results.md), [golden image for the lab](docs/golden-image.md).

## Layout

```
~/k8s-kubespray/            working folder
  k8s-ha-cluster/          this repository
    config/                 *.example in git; your settings.env and settings.local.env (secrets) are git-ignored
    topologies/             NAME.conf (nodes), optional NAME.env (values), NAME.vars.yml (Kubespray variables)
    scripts/                gen-inventory.sh, cluster-test.sh, hyperv-vms.ps1 (lab only)
    ansible/                load balancer and helper playbooks; inventory/ is generated
    infrastructure/         golden image and cloud-init seed (lab only)
    tests/                  availability probe and its workload
    docs/
  kubespray/                upstream checkout (pinned tag)
  kubespray-venv/           its Python environment
  logs/  backups/
```

First step after cloning: `cp config/settings.env.example config/settings.env`.

Config precedence: environment variable > `config/settings.local.env` > `topologies/NAME.env` > `config/settings.env`.

## Status

Tested on the laptop lab (3 masters, Oracle Linux 9.9): fresh build with Kubernetes 1.35.4, rolling upgrade to 1.36.4.
**Not yet tested on real production VMs**, and the `docs/production-*.md` guides say what was never run.

Never commit secrets, kubeconfig files or etcd snapshots.
