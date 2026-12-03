# Laptop lab, single node (1 master + 1 worker): from scratch to upgrade

Commands only, in order. **[PS-Admin]** = Windows PowerShell as administrator, **[WSL]** = Ubuntu terminal.
For 3 masters (HA) use `lab-ha.md`; for ready VMs use `production-single.md`.

| Node | Role | IP |
|---|---|---|
| `k8s-lab-cp01` | master (control plane + etcd) | `192.168.50.11` |
| `k8s-lab-wk01` | worker (applications) | `192.168.50.21` |

Names and IPs: `topologies/single.conf`. All other values: `config/settings.env`; scripts contain none. Background: `golden-image.md`, `troubleshooting.md`, `operations.md`.
No load balancer and no VIP: the API is the master itself, `https://192.168.50.11:6443`. **No HA:** if the master stops, the API stops; if the worker stops, applications stop.
The HA lab uses the same master IP: do not run both at the same time.

**Tested:** this document as a whole has **not been run yet** (the same scripts and playbooks built and upgraded the 3-master lab, see `test-results.md`).

**Rebuilding from scratch to repeat the upgrade:** set `KUBESPRAY_VERSION=v2.31.0` and `KUBE_VERSION=1.35.4` in `config/settings.env` before step 3 (step 4 raises them again). If a local `topologies/single.env` remains from an older cluster, delete it.

## 0. One time only (new laptop or new WSL)

**[PS-Admin]** Hyper-V (reboot afterwards):

```powershell
Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V -All
```

**[WSL]** tools, SSH key, this repo, Kubespray + venv + kubectl (versions from `config/settings.env`; safe to re-run, existing parts are kept):

```bash
sudo apt-get update && sudo apt-get install -y genisoimage openssh-client openssl git python3-venv python3-pip curl
[ -f ~/.ssh/k8s_lab ] || ssh-keygen -t ed25519 -f ~/.ssh/k8s_lab -N "" -C wsl-kubespray
[ -d ~/k8s-kubespray/k8s-ha-cluster ] || git clone https://github.com/shadikul-islam/k8s-ha-cluster ~/k8s-kubespray/k8s-ha-cluster
cd ~/k8s-kubespray/k8s-ha-cluster && cp -n config/settings.env.example config/settings.env    # then edit VM_USER, image path and checksum
source scripts/lib/load-config.sh && load_config .
[ -d "$KUBESPRAY_DIR" ] || git clone https://github.com/kubernetes-sigs/kubespray.git "$KUBESPRAY_DIR"
git -C "$KUBESPRAY_DIR" checkout -q "$KUBESPRAY_VERSION" && git -C "$KUBESPRAY_DIR" describe --tags
[ -d "$KUBESPRAY_VENV" ] || python3 -m venv "$KUBESPRAY_VENV"
source "$KUBESPRAY_VENV/bin/activate" && pip install -U pip && pip install -r "$KUBESPRAY_DIR/requirements.txt"
cd /tmp && curl -fLO "https://dl.k8s.io/release/v$KUBE_VERSION/bin/linux/amd64/kubectl" && curl -fLO "https://dl.k8s.io/release/v$KUBE_VERSION/bin/linux/amd64/kubectl.sha256"
echo "$(cat kubectl.sha256)  kubectl" | sha256sum --check && sudo install -m 0755 kubectl /usr/local/bin/kubectl
```

The golden image must exist at `LAB_IMAGE_PATH` (it is not in git). To build it: `golden-image.md` Section 2.

### Windows folders

Everything the lab keeps on Windows is under `%USERPROFILE%\Documents\HyperV\k8s-ha-cluster` (your Documents folder; keep it out of OneDrive sync). Set the same folder, with your real user name, in `config/settings.env` (`LAB_VM_DIR`, `LAB_SEEDS_DIR`, `LAB_IMAGE_PATH`):

| Folder | Content | If deleted |
|---|---|---|
| `golden-image\` | the template every new VM is copied from | VMs cannot be created until the image is rebuilt |
| `base-vm-export\` | exported hand-installed OS, the starting point of the golden image (only copy) | the OS must be installed again by hand from the ISO |
| `seed-isos\` | per-VM cloud-init ISO (hostname, IP, user) | recreated by the script |
| `vms\` | disks and files of the running lab VMs | the VMs are lost |
| `image-build\` | temporary, only while rebuilding the image | nothing |

## 1. Config (only if you want other values)

**[WSL]**

```bash
cd ~/k8s-kubespray/k8s-ha-cluster
cp -n config/settings.env.example config/settings.env
nano config/settings.env                                            # network, image, CPU/RAM, user, Kubernetes version, VIP
cp -n config/settings.local.env.example config/settings.local.env        # secrets (VM_PASSWORD) go here, not in settings.env: git-ignored, beats settings.env
nano config/settings.local.env                                      # replace the example values (ChangeMe-123!)
```

## 2. Create the VMs

**[PS-Admin]** free RAM (needs `VM_MEM_GB` per VM + 0.5 GB: two VMs at 2.5 GB = 5.5 GB; stopping a VM deletes nothing), then create:

```powershell
Get-VM | Select-Object Name, State | Format-Table -AutoSize
# stop (Stop-VM -Name <name>) any other VM that uses the same IPs or too much RAM
"{0:N1} GB free" -f ((Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory / 1MB)
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass -Force
$repo = '\\wsl.localhost\Ubuntu-24.04\home\sadik\k8s-kubespray\k8s-ha-cluster'
& "$repo\scripts\hyperv-vms.ps1" -Topology single
```

`scripts/hyperv-vms.ps1` checks image checksum, names and RAM, creates switch + NAT if missing, builds one cloud-init seed per VM (`infrastructure/seed/make-seed.sh`), creates and starts the VMs, waits for ping.

## 3. Build the cluster

Run 3.1 to 3.6 in order, all in **one WSL terminal**. Do not close it while a playbook is running: that stops the run.

### 3.1 Load the config

**[WSL]** Run this block in every new terminal or tab, and again after any change in `config/settings.env` (the `unset` line drops previously loaded values, otherwise they win over the file):

```bash
cd ~/k8s-kubespray/k8s-ha-cluster
T=single
unset $(cat config/settings.env config/settings.local.env "topologies/$T.env" 2>/dev/null | sed -n 's/^\([A-Za-z_][A-Za-z0-9_]*\)=.*/\1/p')
source scripts/lib/load-config.sh && load_config . "$T"
```

After 3.2 (venv built) and 3.3 (inventory generated), a new terminal also needs:

```bash
source "$KUBESPRAY_VENV/bin/activate"                          # venv on
source "ansible/inventory/$T/cluster.env" && export KUBECONFIG="$CLUSTER_KUBECONFIG"     # KUBECONFIG file exists after 3.5
```

Changed `config/settings.env` after 3.3? Run the first block above, then 3.3 again, then continue: `cluster.yml` reads the generated inventory, not `settings.env`.

### 3.2 Kubespray at the pinned version

**[WSL]** (`--clear` empties and rebuilds only the Kubespray Python venv; takes a few minutes)

```bash
git -C "$KUBESPRAY_DIR" fetch --tags -q
git -C "$KUBESPRAY_DIR" checkout -q "$KUBESPRAY_VERSION" && git -C "$KUBESPRAY_DIR" describe --tags    # must equal KUBESPRAY_VERSION
python3 -m venv --clear "$KUBESPRAY_VENV" && source "$KUBESPRAY_VENV/bin/activate"
pip install -q -U pip && pip install -q -r "$KUBESPRAY_DIR/requirements.txt"
```

### 3.3 Inventory and node checks

**[WSL]**

```bash
source "$KUBESPRAY_VENV/bin/activate"
scripts/gen-inventory.sh "$T" && source "ansible/inventory/$T/cluster.env"
grep kube_version "ansible/inventory/$T/group_vars/k8s_cluster/lab.yml"                       # must match KUBE_VERSION in config/settings.env
ansible all -i "$INVENTORY" -m ping                                                              # both nodes: pong
ansible all -i "$INVENTORY" -b -m shell -a 'echo firewalld=$(systemctl is-active firewalld)'     # must NOT be "active": stop if it is
```

### 3.4 Kubernetes with Kubespray

**[WSL]** (the 3-master lab took about 20 min):

```bash
mkdir -p ~/k8s-kubespray/logs && cd "$KUBESPRAY_DIR"
ansible-playbook -i "$INVENTORY" cluster.yml -b 2>&1 | tee ~/k8s-kubespray/logs/cluster-$T-$(date +%Y%m%d-%H%M).log    # PLAY RECAP: failed=0
```

### 3.5 kubectl from WSL and checks

**[WSL]** (own kubeconfig file: `~/.kube/k8s-single.conf`)

```bash
cd ~/k8s-kubespray/k8s-ha-cluster && source "ansible/inventory/$T/cluster.env" && mkdir -p ~/.kube
ansible "$FIRST_MASTER" -i "$INVENTORY" -b -m fetch -a "src=/etc/kubernetes/admin.conf dest=$CLUSTER_KUBECONFIG flat=yes" && chmod 600 "$CLUSTER_KUBECONFIG"
export KUBECONFIG="$CLUSTER_KUBECONFIG"
kubectl config set-cluster "$KUBE_CLUSTER_NAME" --server="$API_URL"
kubectl get nodes -o wide                                                          # 2 nodes, both Ready
kubectl get pods -A --field-selector=status.phase!=Running,status.phase!=Succeeded   # expect: No resources found
```

### 3.6 Test the cluster

**[WSL]** one command runs all non-disruptive tests (a few minutes). A failed test does not stop the others:

```bash
cd ~/k8s-kubespray/k8s-ha-cluster && scripts/cluster-test.sh "$T"
```

Each test ends with `PASS`, `FAIL` (error printed), `WARN` (needs a decision) or `SKIP` (not installed). The load balancer test shows `SKIP` here. A summary is at the end and the full report is saved under `TEST_LOG_DIR` (`~/k8s-kubespray/logs/test-*.log`). It creates and removes one temporary namespace (`TEST_NAMESPACE`). What it does not cover: `test-checklist.md`.

New terminal later: `export KUBECONFIG=~/.kube/k8s-single.conf`.
Day-2 tasks: `operations.md`. If something fails: `troubleshooting.md`.

## 4. Upgrade the cluster

Example: Kubespray `v2.31.0` / Kubernetes `1.35.4` -> `v2.32.0` / `1.36.4`. Run 4.1 to 4.7 in order. Two terminal tabs: **Terminal 1** runs everything; **Terminal 2** is needed only for the probe (4.4 to 4.6).
**There is downtime:** the API stops while the only master is upgraded, and applications stop while the only worker is drained.
There is **no downgrade**. If the upgrade cannot be repaired, the tested way back is: destroy (step 5) and rebuild. Restoring the snapshot into a live cluster has never been tested. Close other programs on Windows first.

**Terminal 1** closed or new? Run this first:

```bash
cd ~/k8s-kubespray/k8s-ha-cluster
T=single
unset $(cat config/settings.env config/settings.local.env "topologies/$T.env" 2>/dev/null | sed -n 's/^\([A-Za-z_][A-Za-z0-9_]*\)=.*/\1/p')
source scripts/lib/load-config.sh && load_config . "$T"
source "$KUBESPRAY_VENV/bin/activate"
source "ansible/inventory/$T/cluster.env" && export KUBECONFIG="$CLUSTER_KUBECONFIG"
```

### 4.1 Baseline

**[WSL]** (continue only with `failed: 0`)

```bash
cd ~/k8s-kubespray/k8s-ha-cluster && source "$KUBESPRAY_VENV/bin/activate" && source "ansible/inventory/$T/cluster.env" && export KUBECONFIG="$CLUSTER_KUBECONFIG"
scripts/cluster-test.sh "$T"
kubectl version && kubectl get nodes -o wide
```

### 4.2 etcd snapshot

**[WSL]** save on the master, copy to WSL, check, remove the copy on the node. The file holds every Secret: never commit or share it.

```bash
S=snapshot-pre-upgrade-$(date +%Y%m%d-%H%M).db
mkdir -p ~/k8s-kubespray/backups && chmod 700 ~/k8s-kubespray/backups
kubectl -n kube-system exec "etcd-$FIRST_MASTER" -- etcdctl --endpoints=https://127.0.0.1:2379 --cacert=/etc/kubernetes/ssl/etcd/ca.crt --cert=/etc/kubernetes/ssl/etcd/server.crt --key=/etc/kubernetes/ssl/etcd/server.key snapshot save "/var/lib/etcd/$S"
ansible "$FIRST_MASTER" -i "$INVENTORY" -b -m fetch -a "src=/var/lib/etcd/$S dest=$HOME/k8s-kubespray/backups/ flat=yes" && chmod 600 ~/k8s-kubespray/backups/"$S"
ansible "$FIRST_MASTER" -i "$INVENTORY" -b -m command -a "/usr/local/bin/etcdutl snapshot status /var/lib/etcd/$S -w table"      # shows revision and key count
ansible "$FIRST_MASTER" -i "$INVENTORY" -b -m file -a "path=/var/lib/etcd/$S state=absent"
ls -l ~/k8s-kubespray/backups/
```

### 4.3 New versions

**[WSL]** change two values: `KUBESPRAY_VERSION=v2.32.0` and `KUBE_VERSION=1.36.4` (no `v` on `KUBE_VERSION`):

```bash
nano config/settings.env
unset $(cat config/settings.env config/settings.local.env "topologies/$T.env" 2>/dev/null | sed -n 's/^\([A-Za-z_][A-Za-z0-9_]*\)=.*/\1/p')
source scripts/lib/load-config.sh && load_config . "$T" && echo "$KUBESPRAY_VERSION $KUBE_VERSION"
```

**[WSL]** Kubespray at the new tag, fresh venv, new inventory:

```bash
git -C "$KUBESPRAY_DIR" fetch --tags -q
git -C "$KUBESPRAY_DIR" checkout -q "$KUBESPRAY_VERSION" && git -C "$KUBESPRAY_DIR" describe --tags    # must equal KUBESPRAY_VERSION
python3 -m venv --clear "$KUBESPRAY_VENV" && source "$KUBESPRAY_VENV/bin/activate"
pip install -q -U pip && pip install -q -r "$KUBESPRAY_DIR/requirements.txt"
scripts/gen-inventory.sh "$T" && source "ansible/inventory/$T/cluster.env"
grep kube_version "ansible/inventory/$T/group_vars/k8s_cluster/lab.yml"                       # must show the new version
ansible all -i "$INVENTORY" -m ping
```

### 4.4 Start the probe (Terminal 2)

**[WSL, Terminal 1]** test workload (NodePort), scaled to 1 pod because one worker holds only one of them:

```bash
cd ~/k8s-kubespray/k8s-ha-cluster
kubectl apply -f tests/restart/workload.yaml
kubectl -n restart-test scale deployment echo --replicas=1
kubectl -n restart-test rollout status deployment echo --timeout=180s
```

**[WSL, Terminal 2]** open a new terminal tab and run:

```bash
cd ~/k8s-kubespray/k8s-ha-cluster
T=single
source scripts/lib/load-config.sh && load_config . "$T"
source "$KUBESPRAY_VENV/bin/activate"                          # venv on
source "ansible/inventory/$T/cluster.env" && export KUBECONFIG="$CLUSTER_KUBECONFIG"
PORT=$(kubectl -n restart-test get svc echo -o jsonpath='{.spec.ports[0].nodePort}')
URLS=$(for ip in $(kubectl get nodes -o jsonpath='{.items[*].status.addresses[?(@.type=="InternalIP")].address}'); do echo "http://$ip:$PORT"; done)
mkdir -p ~/k8s-kubespray/logs && tests/restart/probe.sh "$API_URL/readyz" $URLS | tee ~/k8s-kubespray/logs/probe-upgrade-$(date +%Y%m%d-%H%M).log
```

Column 1 is the API on the master, then one column per node. Failures while a node is being upgraded are expected here. Leave it running and go back to Terminal 1.

### 4.5 Upgrade

**[WSL, Terminal 1]** Do not close this terminal while it runs. One node at a time; before each node it asks: press `Enter` to continue (check the probe and `kubectl get nodes` first). The 3-master lab took about an hour; this one has not been timed.

```bash
mkdir -p ~/k8s-kubespray/logs && cd "$KUBESPRAY_DIR"
ansible-playbook -i "$INVENTORY" upgrade-cluster.yml -b -e '{"upgrade_node_confirm": true}' 2>&1 | tee ~/k8s-kubespray/logs/upgrade-$T-$(date +%Y%m%d-%H%M).log    # PLAY RECAP: failed=0
```

**Stuck** (the log shows no new line for 10+ minutes and no `Press Enter` question)? If no node was cordoned yet (`kubectl get nodes` shows no `SchedulingDisabled`): press `Ctrl+C` (then `A` if Ansible asks), then in Terminal 1:

```bash
cd ~/k8s-kubespray/k8s-ha-cluster
pkill -f "ssh: $HOME/.ansible/cp/"                       # close Ansible's old SSH connections (WSL only)
ansible all -i "$INVENTORY" -b -T 20 -m shell -a 'uptime; free -m | head -2; df -h / | tail -1'
kubectl get nodes
```

All nodes answer and are `Ready`: run the upgrade command again. If a node is already `SchedulingDisabled`, stop and check the log first.

If it fails: do not re-run blindly. Keep the log, check `kubectl get nodes` (a node may be left `SchedulingDisabled`).

### 4.6 Stop the probe and count failures

**Terminal 2:** `Ctrl+C`. Then in **Terminal 1**:

```bash
F=$(ls -t ~/k8s-kubespray/logs/probe-upgrade-*.log | head -1); echo "$F"
awk -F'  ' '{n++; for(i=2;i<=NF;i++){split($i,a,":"); if(a[1] ~ /^[0-9][0-9][0-9]$/){c=i-1; if(c>m)m=c; if(a[1]!="200"){f[c]++; if(!(c in first))first[c]=$1; last[c]=$1}}}} END{print "rounds=" n; for(c=1;c<=m;c++) print "column " c ": failed=" f[c]+0, first[c], last[c]}' "$F"
```

### 4.7 kubectl update and checks

**[WSL, Terminal 1]**

```bash
cd /tmp && curl -fLO "https://dl.k8s.io/release/v$KUBE_VERSION/bin/linux/amd64/kubectl" && curl -fLO "https://dl.k8s.io/release/v$KUBE_VERSION/bin/linux/amd64/kubectl.sha256"
echo "$(cat kubectl.sha256)  kubectl" | sha256sum --check && sudo install -m 0755 kubectl /usr/local/bin/kubectl
cd ~/k8s-kubespray/k8s-ha-cluster && ansible "$FIRST_MASTER" -i "$INVENTORY" -b -m fetch -a "src=/etc/kubernetes/admin.conf dest=$CLUSTER_KUBECONFIG flat=yes" && chmod 600 "$CLUSTER_KUBECONFIG"
kubectl config set-cluster "$KUBE_CLUSTER_NAME" --server="$API_URL"
kubectl delete -f tests/restart/workload.yaml --ignore-not-found      # the bare "client" pod is already gone after a drain
kubectl wait --for=delete namespace/restart-test --timeout=180s
kubectl version && kubectl get nodes -o wide
scripts/cluster-test.sh "$T"
```

## 5. Destroy the cluster (delete the VMs)

This **deletes the VMs of the topology with their disks and seed ISOs**. All cluster data is lost. Other VMs and the golden image are not touched.
Need something from the cluster? Take an etcd snapshot first (`operations.md`).

**Before changing node names in `topologies/*.conf`, destroy first:** the script finds the VMs by the names in that file.

**5.1 [PS-Admin]** look at what exists:

```powershell
Get-VM | Select-Object Name, State | Format-Table -AutoSize
```

**5.2 [PS-Admin]** destroy (it lists the nodes; check the names, then type `yes`):

```powershell
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass -Force
$repo = '\\wsl.localhost\Ubuntu-24.04\home\sadik\k8s-kubespray\k8s-ha-cluster'
& "$repo\scripts\hyperv-vms.ps1" -Topology single -Destroy
Get-VM | Select-Object Name, State | Format-Table -AutoSize        # the destroyed nodes must be gone
```

**5.3 [WSL]** remove the generated inventory and kubeconfig of that topology (nothing in git). `topologies/single.env`, if present, holds values of the destroyed cluster only:

```bash
cd ~/k8s-kubespray/k8s-ha-cluster
T=single
rm -rf -- "ansible/inventory/${T:?}"
rm -f -- "$HOME/.kube/k8s-${T:?}.conf" "topologies/${T:?}.env"
```

To build again: step 2.

Measured results of the 3-master lab: `test-results.md`.
