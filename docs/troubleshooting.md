# Troubleshooting (problems actually seen)

## Cluster build and upgrade

| Symptom | Cause | Fix |
|---|---|---|
| `Stop if unsupported version of Kubernetes`, `'<' not supported between 'str' and 'int'` | `KUBE_VERSION` written with a leading `v` | write `1.35.4`; regenerate the inventory |
| A value changed in `settings.env` has no effect | the shell still holds the old value, or the inventory was not regenerated | `unset` it (see the terminal setup block), load again, run `gen-inventory.sh` |
| Run is silent 10+ minutes, no `Press Enter` | an SSH task hung (seen once in an upgrade download phase) | only if no node is cordoned: `Ctrl+C`, `pkill -f "ssh: $HOME/.ansible/cp/"`, ping the nodes, run again |
| Upgrade log silent, waiting | per-node confirmation | press `Enter` |
| `upgrade-cluster.yml` fails on `upgrade_node_confirm` | passed as a string | `-e '{"upgrade_node_confirm": true}'` |
| Pods `Evicted`, `MemoryPressure` after an upgrade | too little RAM on the nodes | check `kubectl describe node`, add RAM |
| `cluster.yml` failed during downloads | stalled download | run it again |
| `cluster.yml` failed after `kubeadm init`, nodes `NotReady` | running again on top does not heal it | `reset.yml -b -e reset_confirmation=yes` (destroys the cluster), then `cluster.yml` |
| `lookup k8s-api... no such host` on a node | `api-dns.yml` was skipped | run it, retry |
| `kubectl` from the control node: `no such host` | the API name exists only on the nodes | `kubectl config set-cluster "$KUBE_CLUSTER_NAME" --server="$API_URL"` |
| HAProxy backends DOWN, `Connection refused` | no apiserver yet | expected before `cluster.yml` |
| HAProxy backends DOWN, `Permission denied` | SELinux | boolean `haproxy_connect_any` (set by the role) |
| `kube_owner ... cilium requires root` | Kubespray default | `KUBE_OWNER=root` |
| `kubectl: command not found` through `ansible -b` | sudo PATH | `/usr/local/bin/kubectl` |
| `etcdctl`: certificate file missing | wrong path | `/etc/kubernetes/ssl/etcd/` |
| `ansible: command not found` | venv not active | `source "$KUBESPRAY_VENV/bin/activate"` |
| Drain: `would violate the pod's disruption budget` | PDB allows zero disruptions | fix the PDB, drain again, `uncordon` |
| `firewalld=active` before build | Kubespray does not manage firewalld | decide first (`production-ha.md` or `production-single.md`, section 5) |
| SSH warns about a changed host key | rebuilt VM, same IP | `ssh-keygen -R <ip>` |

## Hyper-V lab: VMs and image

Check a new VM by hand (load the config first, so `VM_USER` is set; replace IPs):

```bash
for ip in 192.168.50.11 192.168.50.12; do
  ssh -i ~/.ssh/k8s_lab -o StrictHostKeyChecking=accept-new "$VM_USER@$ip" 'hostnamectl --static; cat /etc/machine-id; sudo -n true && echo SUDO_OK; cloud-init status; sudo dnf -q makecache && echo DNF_OK'
done
```

| Symptom | Cause | Fix |
|---|---|---|
| `No route to host` after start | VM never got its IP | `vmconnect localhost <vm>`, `cloud-init status --long` |
| `Address default is not a valid ip address` | cloud-init route syntax | `to: 0.0.0.0/0` (already in `make-seed.sh`) |
| Hostname set but no IP, `Selected renderer 'sysconfig'` | wrong network renderer | NetworkManager renderer (already in `prepare.sh`) |
| Console login fails for the image build user | locked on purpose | use `VM_USER` / `VM_PASSWORD` |
| `Start-VM`: not enough memory | host RAM full | close programs, stop other VMs, or lower `VM_MEM_GB` |
| Seed ISO rebuild has no effect | ISO locked while the VM runs | stop the VM first |
| New VM cannot write its disk | read-only image flag copied | the script clears it |
