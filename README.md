# Multi-master Kubernetes PoC (Hyper-V + Kubespray)
 
A production-like 3-node, multi-master Kubernetes cluster on a single Windows laptop.
Three Oracle Linux 9 VMs on Hyper-V, driven by Ansible and Kubespray from WSL2.
This file is the runbook: following it top to bottom rebuilds everything.
 
Status legend used below:
 
- **Verified**: run successfully on this setup.
- **Not yet run**: planned, commands are untested. Do not trust them blindly.
## 1. What this builds
 
| Item | Value |
|---|---|
| Host | Windows 11 Pro, 16 GB RAM, Hyper-V |
| VMs | master1, master2, master3 (Oracle Linux 9.9, 2 vCPU, 3 GB RAM, 25 GB disk each) |
| Network | Hyper-V internal switch `k8s-lab`, 192.168.50.0/24, host side 192.168.50.1 (NAT) |
| Node IPs | master1 .11, master2 .12, master3 .13 |
| API VIP | 192.168.50.10 (keepalived), HAProxy on :8443 forwards to every apiserver :6443 |
| API name | `k8s-api.poc.internal` (mapped to the VIP in `/etc/hosts` by `playbooks/api-dns.yml`) |
| Kubernetes | 1.36.4 via Kubespray v2.32.0 (containerd, Cilium, kube-proxy). Built on 1.35.8, upgraded in place (Section 7) |
| etcd | stacked, run by kubeadm as static pods (`etcd_deployment_type: kubeadm`) |
| Pod / Service CIDR | 10.244.0.0/16 / 10.96.0.0/12 |
| Control machine | WSL2 Ubuntu 24.04 (Ansible runs here, not on Windows) |
 
Design notes:
 
- HAProxy and keepalived run on the same three masters (no spare RAM for separate LB VMs).
- Masters are also workers (`kube_node` includes them) and are not tainted.
- Control plane components talk to their local apiserver. Workers and external clients use the VIP.
- Kubespray is an external dependency (like a Helm chart). This repo holds only our inventory, variables and the load balancer layer.
## 2. Where to run what (most common mistake)
 
| Where | What |
|---|---|
| Windows, **Admin PowerShell** | Hyper-V, VM power, checkpoints |
| **WSL**, in `~/k8s-lab/k8s-poc` | our playbooks, ad-hoc `ansible ...` checks |
| **WSL**, in `~/k8s-lab/kubespray` | `cluster.yml`, `reset.yml`, `upgrade-cluster.yml` |
 
Running `ansible` from the wrong directory gives `No inventory was parsed`, because `ansible.cfg` is read from the current directory.
 
Every WSL session starts with:
 
```bash
source ~/k8s-lab/kubespray-venv/bin/activate
```
 
## 3. Repository layout
 
```
k8s-poc/
  ansible.cfg
  README.md
  docs/POC-RESULTS.md                 what was tested, measured numbers, open tests
  .gitignore
  inventory/
    hosts.yaml
    group_vars/
      all/lb.yml                      VIP, ports, API name, values handed to Kubespray
      all/etcd.yml                    etcd_deployment_type: kubeadm
      k8s_cluster/zz-poc-overrides.yml  version, CNI, CIDRs, kube_owner
  playbooks/
    bootstrap-sudo.yml                passwordless sudo for the automation user
    lb.yml                            HAProxy + keepalived on the masters
    api-dns.yml                       API name -> VIP in /etc/hosts
  roles/
    haproxy/
    keepalived/
```
 
Other directories (not in this repo):
 
```
~/k8s-lab/kubespray          Kubespray, tag v2.32.0
~/k8s-lab/kubespray-venv     Python venv with Ansible
~/k8s-lab/backups            etcd snapshots (contain all Secrets, never commit)
~/k8s-lab/*.log              run logs
```
 
Key variables:
 
```yaml
# inventory/group_vars/all/lb.yml
lb_vip: 192.168.50.10
lb_frontend_port: 8443
lb_backend_port: 6443
lb_vip_prefix: 24
lb_vrrp_id: 51
lb_api_fqdn: k8s-api.poc.internal
 
loadbalancer_apiserver:
  address: "{{ lb_vip }}"
  port: "{{ lb_frontend_port }}"
apiserver_loadbalancer_domain_name: "{{ lb_api_fqdn }}"
supplementary_addresses_in_ssl_keys:
  - "{{ lb_vip }}"
```
 
```yaml
# inventory/group_vars/all/etcd.yml
etcd_deployment_type: kubeadm
```
 
```yaml
# inventory/group_vars/k8s_cluster/zz-poc-overrides.yml
kube_version: "1.36.4"     # a fresh build lands directly on 1.36.4; pass -e kube_version=1.35.8 for the old version
kube_network_plugin: cilium
kube_pods_subnet: 10.244.0.0/16
kube_service_addresses: 10.96.0.0/12
kube_owner: root          # Cilium preflight requires root
```
 
keepalived priorities are per host in `inventory/hosts.yaml` (master1 150, master2 100, master3 50).
 
HAProxy health check (`roles/haproxy/defaults/main.yml`). This is an HTTPS `/readyz` check, not a TCP check, see Section 7 (Upgrade) for why:
 
```yaml
haproxy_health_uri: /readyz
haproxy_check_params: "check check-ssl verify none inter 2s fall 2 rise 2 on-marked-down shutdown-sessions"
```
 
## 4. Build from scratch
 
**Status of Part A to E: Verified** (the notes were taken while building).
 
### Part A. Windows host (Admin PowerShell)
 
```powershell
# Enable Hyper-V (reboot afterwards)
Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V -All
Get-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V-All | Select-Object FeatureName, State
Get-Service vmms
 
# Folders
New-Item -ItemType Directory -Force C:\ISO, C:\HyperV
 
# Internal switch + NAT
New-VMSwitch -SwitchName "k8s-lab" -SwitchType Internal
New-NetIPAddress -IPAddress 192.168.50.1 -PrefixLength 24 -InterfaceAlias "vEthernet (k8s-lab)"
New-NetNat -Name "k8s-lab-nat" -InternalIPInterfaceAddressPrefix 192.168.50.0/24
 
# Check
Get-VMSwitch
Get-NetNat
Get-NetIPAddress -InterfaceAlias "vEthernet (k8s-lab)" -AddressFamily IPv4
```
 
Download the Oracle Linux 9.9 DVD ISO from https://yum.oracle.com/oracle-linux-isos.html and put it in `C:\ISO`.
 
### Part B. Base VM (named k8s-base, becomes master1)
 
```powershell
$vm  = "k8s-base"
$iso = "C:\ISO\OracleLinux-R9-U9-x86_64-dvd.iso"
New-VM -Name $vm -Generation 2 -MemoryStartupBytes 3GB -NewVHDPath "C:\HyperV\$vm.vhdx" -NewVHDSizeBytes 25GB -SwitchName "k8s-lab"
Set-VM -Name $vm -AutomaticCheckpointsEnabled $false
Set-VMProcessor -VMName $vm -Count 2
Set-VMMemory -VMName $vm -DynamicMemoryEnabled $false
Set-VMFirmware -VMName $vm -EnableSecureBoot On -SecureBootTemplate MicrosoftUEFICertificateAuthority
Add-VMDvdDrive -VMName $vm -Path $iso
Set-VMFirmware -VMName $vm -FirstBootDevice (Get-VMDvdDrive -VMName $vm)
Start-VM -Name $vm
vmconnect.exe localhost $vm
```
 
Installer choices:
 
- Users: a `root` user and a user named `master1` with administrator rights. Lab convention: root password `root`. Use the **same password for the admin user on all three VMs** (the `-K` prompt later asks only once).
- Network and Host Name: host name `master1`, IPv4 Manual, address 192.168.50.11, netmask 24, gateway 192.168.50.1, DNS 8.8.8.8, Ethernet On.
Delete and redo (if the install goes wrong):
 
```powershell
Stop-VM -Name k8s-base -TurnOff -Force
Get-VMCheckpoint -VMName k8s-base | Remove-VMCheckpoint
Remove-VM -Name k8s-base -Force
Remove-Item C:\HyperV\k8s-base*.vhdx, C:\HyperV\k8s-base*.avhdx -ErrorAction SilentlyContinue
```
 
After the installer finishes:
 
```powershell
Set-VMDvdDrive -VMName k8s-base -Path $null
```
 
Prepare the OS (SSH or console into 192.168.50.11 as master1):
 
```bash
sudo systemctl set-default multi-user.target
sudo systemctl isolate multi-user.target
cat /etc/oracle-release; ip -4 addr show; ping -c 3 8.8.8.8; free -m; df -h /
 
# swap off (Kubernetes requirement)
sudo swapoff -a
sudo sed -i.bak '/\sswap\s/ s/^/#/' /etc/fstab
swapon --show; grep swap /etc/fstab
 
# time
sudo timedatectl set-timezone Asia/Dhaka
sudo systemctl enable --now chronyd
timedatectl
 
# firewall off for the PoC (see deviations)
sudo systemctl disable --now firewalld
 
# node names
sudo tee -a /etc/hosts <<'EOF'
192.168.50.11 master1
192.168.50.12 master2
192.168.50.13 master3
EOF
 
# trim services and crash kernel memory
sudo systemctl disable --now cups.service cups.socket cups.path avahi-daemon.service avahi-daemon.socket ModemManager.service
sudo systemctl disable --now kdump.service
sudo grubby --update-kernel=ALL --remove-args="crashkernel"
```
 
Do **not** add an API name to `/etc/hosts` here. `playbooks/api-dns.yml` does that later. (An old `rke2-api` line from the first plan is obsolete, see Section 8.)
 
### Part C. Clone to master2 and master3
 
Keep master1 powered **off** until both clones are configured. A clone starts with IP .11 and would collide with master1.
 
```powershell
Stop-VM -Name k8s-base
Get-VM -Name k8s-base | Select-Object Name, State
Rename-VM -Name k8s-base -NewName master1      # the disk file stays k8s-base.vhdx
 
$src = "C:\HyperV\k8s-base.vhdx"
foreach ($n in "master2","master3") {
  Copy-Item $src "C:\HyperV\$n.vhdx"
  New-VM -Name $n -Generation 2 -MemoryStartupBytes 3GB -VHDPath "C:\HyperV\$n.vhdx" -SwitchName "k8s-lab"
  Set-VM -Name $n -AutomaticCheckpointsEnabled $false
  Set-VMProcessor -VMName $n -Count 2
  Set-VMMemory -VMName $n -DynamicMemoryEnabled $false
  Set-VMFirmware -VMName $n -EnableSecureBoot On -SecureBootTemplate MicrosoftUEFICertificateAuthority
}
Get-VM | Select-Object Name, State, MemoryStartup, ProcessorCount
```
 
Configure master2 (the clone answers on .11 because master1 is off):
 
```powershell
Start-VM -Name master2
ssh master1@192.168.50.11
```
```bash
sudo hostnamectl set-hostname master2
sudo nmcli connection modify eth0 ipv4.addresses 192.168.50.12/24   # check the name first: nmcli connection show
sudo rm -f /etc/machine-id && sudo systemd-machine-id-setup
sudo rm -f /etc/ssh/ssh_host_* && sudo ssh-keygen -A
sudo reboot
```
 
Repeat for master3 (`hostnamectl set-hostname master3`, address 192.168.50.13/24). Check:
 
```bash
ssh master1@192.168.50.13
hostnamectl | head -3; ip -4 addr show eth0; cat /etc/machine-id
```
 
Then start master1 (`Start-VM -Name master1`) and confirm `ping -c 2 master2` and `ping -c 2 master3` from it.
 
### Part D. Rename the login user on master2 and master3
 
The login user must match the host name (the inventory uses `ansible_user: masterN`). Use the **console** as root, not SSH as master1, because the user must not be logged in.
 
```powershell
vmconnect.exe localhost master2      # login: root / root
```
```bash
pkill -KILL -u master1
usermod -l master2 -d /home/master2 -m -c master2 master1
groupmod -n master2 master1
id master2
grep -r master1 /etc/sudoers /etc/sudoers.d
```
 
Same for master3 with `master3`. Then the first checkpoint (cluster does not exist yet, so this is safe):
 
```powershell
Get-VM master1, master2, master3 | Checkpoint-VM -SnapshotName "clean-os"
Get-VMCheckpoint -VMName master1, master2, master3 | Select VMName, Name, CreationTime
```
 
### Part E. WSL2 control machine
 
PowerShell:
 
```powershell
@"
[wsl2]
memory=2GB
processors=2
networkingMode=mirrored
"@ | Set-Content -Path "$env:USERPROFILE\.wslconfig"
Get-Content "$env:USERPROFILE\.wslconfig"
wsl --install -d Ubuntu-24.04
wsl --shutdown        # needed whenever .wslconfig changes
```
 
Inside WSL:
 
```bash
ssh-keygen -t ed25519 -f ~/.ssh/k8s_lab -C "wsl-kubespray" -N ""
ssh-copy-id -i ~/.ssh/k8s_lab.pub master1@192.168.50.11
ssh-copy-id -i ~/.ssh/k8s_lab.pub master2@192.168.50.12
ssh-copy-id -i ~/.ssh/k8s_lab.pub master3@192.168.50.13
 
# key login check (sudo may still ask for a password at this point)
for h in master1@192.168.50.11 master2@192.168.50.12 master3@192.168.50.13; do
  ssh -i ~/.ssh/k8s_lab -o IdentitiesOnly=yes -o BatchMode=yes $h 'hostname; whoami; sudo -n true 2>&1 | head -1'
done
 
sudo apt update
sudo apt install -y git python3-venv python3-pip tmux
 
mkdir -p ~/k8s-lab && cd ~/k8s-lab
git clone https://github.com/kubernetes-sigs/kubespray.git
cd kubespray && git checkout -q v2.32.0 && git describe --tags
 
cd ~/k8s-lab
python3 -m venv kubespray-venv
source kubespray-venv/bin/activate
pip install -U pip
cd kubespray && pip install -r requirements.txt
ansible --version | head -3
```
 
VS Code (Windows) with WSL: add this to `~/.bashrc`, then `code .` works:
 
```bash
export PATH="$PATH:/mnt/c/Users/<windows-user>/AppData/Local/Programs/Microsoft VS Code/bin"
```
 
Get this repo into `~/k8s-lab/k8s-poc` (`git clone <your private remote> ~/k8s-lab/k8s-poc`). Set `git config --global user.name/user.email` before the first commit. Branch is `master`; rename with `git branch -M main` if you prefer.
 
## 5. Build the cluster (the repeatable part)
 
**Status: Verified** (final successful run: 20 min 48 s, all three nodes `failed=0`).
 
Order matters. Steps 1 to 3 run from `k8s-poc`, step 4 from `kubespray`.
 
```bash
source ~/k8s-lab/kubespray-venv/bin/activate
cd ~/k8s-lab/k8s-poc
ansible all -m ping                                   # connectivity check
 
# 1. passwordless sudo for the automation user (asks the sudo password once)
ansible-playbook playbooks/bootstrap-sudo.yml -K
 
# 2. HAProxy + keepalived on the masters
ansible-playbook playbooks/lb.yml
 
# 3. API name -> VIP in /etc/hosts on every node
ansible-playbook playbooks/api-dns.yml
ansible k8s_cluster -m shell -a 'getent hosts k8s-api.poc.internal'
ansible master1 -m shell -a 'curl -sk -o /dev/null -w "%{http_code}\n" https://k8s-api.poc.internal:8443/readyz'   # expect 200 once an apiserver exists
```
 
Why this order: step 1 removes the password prompts for everything after it. Step 3 must be done before `cluster.yml`, otherwise joining fails with `lookup k8s-api.poc.internal ... no such host`.
 
Step 4, in tmux so a closed terminal cannot kill a 20 minute run. Use a **new log name each run** (`tee` overwrites an existing file):
 
```bash
tmux new -s k8s            # later: tmux attach -t k8s
source ~/k8s-lab/kubespray-venv/bin/activate
cd ~/k8s-lab/kubespray
ansible-playbook -i ~/k8s-lab/k8s-poc/inventory/hosts.yaml cluster.yml -b 2>&1 | tee ~/k8s-lab/cluster-run-N.log
```
 
Which Kubernetes version a fresh build installs is decided by `kube_version` in `zz-poc-overrides.yml` (now 1.36.4). To rebuild the old version, for example to rehearse the upgrade again, add `-e kube_version=1.35.8` or restore the checkpoint in Section 7.
 
Notes:
 
- tmux scrolling: `Ctrl+b` then `[`, then PgUp/PgDn, `q` to leave. Detach with `Ctrl+b` then `d`.
- If one task sits for more than 5 minutes (downloads can stall), measure the rate: read `/sys/class/net/eth0/statistics/rx_bytes` twice a few seconds apart on the node. If it does not move, `Ctrl+C` and run again. A run that failed during downloads is safe to repeat.
- Do not re-run `cluster.yml` on top of a run that already failed **after** `kubeadm init`. Reset first (Section 7).
- Keep Windows from sleeping during long runs, and restore the power settings afterwards.
## 6. Verify (Verified)
 
All commands from `~/k8s-lab/k8s-poc`. On the nodes `kubectl` lives in `/usr/local/bin`, which `sudo` does not have on its PATH, so use the full path.
 
```bash
KC='/usr/local/bin/kubectl --kubeconfig /etc/kubernetes/admin.conf'
 
ansible master1 -b -m shell -a "$KC get nodes -o wide"
ansible master1 -b -m shell -a "$KC get pods -A -o wide"
```
 
Expect: three nodes `Ready`; `etcd-*`, `kube-apiserver-*`, `cilium-*`, `coredns` all `Running`.
 
API certificate must contain the name and the VIP:
 
```bash
ansible k8s_cluster -b -m shell -a 'openssl x509 -in /etc/kubernetes/pki/apiserver.crt -noout -ext subjectAltName'
```
 
etcd members (note the certificate path inside the etcd pod is `/etc/kubernetes/ssl/etcd/`, not `pki`):
 
```bash
ansible master1 -b -m shell -a "$KC -n kube-system exec etcd-master1 -- etcdctl --endpoints=https://192.168.50.11:2379,https://192.168.50.12:2379,https://192.168.50.13:2379 --cacert=/etc/kubernetes/ssl/etcd/ca.crt --cert=/etc/kubernetes/ssl/etcd/server.crt --key=/etc/kubernetes/ssl/etcd/server.key endpoint status -w table"
```
 
Expect: one `IS LEADER = true`, equal `RAFT TERM`, empty `ERRORS`.
 
Who holds the VIP, and HAProxy backend state:
 
```bash
ansible k8s_cluster -b -m shell -a 'ip -4 addr | grep -c 192.168.50.10 || true'      # 1 on exactly one node
ansible master1 -b -m shell -a 'journalctl -u haproxy --no-pager | grep -E "is UP|is DOWN" | tail -8'
```
 
(`|| true` stops Ansible from reporting `FAILED` when `grep -c` finds 0 matches.)
 
## 7. Operations
 
### Start and stop the lab
 
```powershell
Start-VM -Name master1,master2,master3      # wait about 3 minutes
Stop-VM  -Name master1,master2,master3      # graceful
```
 
After a cold start check nodes, pods and the VIP as in Section 6.
 
### kubectl and SSH from WSL
 
**Verified** (end result: `kubectl get nodes` works from WSL through the VIP). The install commands are the standard upstream ones.
 
```bash
cd /tmp
curl -LO https://dl.k8s.io/release/v1.36.4/bin/linux/amd64/kubectl
curl -LO https://dl.k8s.io/release/v1.36.4/bin/linux/amd64/kubectl.sha256
echo "$(cat kubectl.sha256)  kubectl" | sha256sum --check      # expect: kubectl: OK
sudo install -m 0755 kubectl /usr/local/bin/kubectl
 
mkdir -p ~/.kube
cd ~/k8s-lab/k8s-poc
ansible master1 -b -m fetch -a 'src=/etc/kubernetes/admin.conf dest=/home/sadik/.kube/config flat=yes'
chmod 600 ~/.kube/config
kubectl config get-clusters                    # the real cluster name is cluster.local
kubectl config set-cluster cluster.local --server=https://192.168.50.10:8443
kubectl get nodes
```
 
Why the IP: WSL cannot resolve `k8s-api.poc.internal` (that name lives in the nodes' `/etc/hosts`), and the API certificate contains the VIP in its SAN, so TLS still verifies. Type the real cluster name: copying a placeholder such as `NAME` creates a new, empty cluster entry (remove it with `kubectl config delete-cluster NAME`). `admin.conf` is a cluster-admin credential: never commit it.
 
SSH without typing the key every time (the user names equal the host names). Add this to `~/.ssh/config` **once**, then `ssh master1` works:
 
```
Host master1
  HostName 192.168.50.11
  User master1
  IdentityFile ~/.ssh/k8s_lab
  IdentitiesOnly yes
```
 
Repeat the block for master2 (.12) and master3 (.13). Then `chmod 600 ~/.ssh/config`.
 
### Reset (back to a clean OS, keeps HAProxy and keepalived)
 
**Verified.** About 5 minutes.
 
```bash
cd ~/k8s-lab/kubespray
ansible-playbook -i ~/k8s-lab/k8s-poc/inventory/hosts.yaml reset.yml -b -e reset_confirmation=yes 2>&1 | tee ~/k8s-lab/reset-N.log
```
 
The `/etc/hosts` entry for the API name survives a reset. Then run `cluster.yml` again.
 
### Hyper-V checkpoints
 
- `clean-os` and `lb-ready` exist on all three VMs. Use them only to return to a state **before the cluster existed**.
- Once etcd holds data, take a checkpoint only with **all three VMs powered off**, so the three etcd copies stay consistent (**Verified**, checkpoint `cluster-1.35.8-ready` was taken this way and used for a cold start):
```powershell
Stop-VM -Name master1,master2,master3
Checkpoint-VM -Name master1,master2,master3 -SnapshotName cluster-1.35.8-ready
Get-VMCheckpoint -VMName master1,master2,master3 | Select VMName,Name
Start-VM -Name master1,master2,master3
```
 
To go back to that state later, power off all three, restore **all three** to the same checkpoint (never one alone, etcd would diverge), start them, then re-apply `lb.yml` if the load balancer config changed since:
 
```powershell
Stop-VM -Name master1,master2,master3 -TurnOff
foreach ($v in 'master1','master2','master3') { Restore-VMCheckpoint -VMName $v -Name cluster-1.35.8-ready -Confirm:$false }
Start-VM -Name master1,master2,master3
```
 
(The restore loop is the standard Hyper-V command and has not been run in this lab.)
 
### etcd snapshot
 
**Verified (save, inspect, and restore into a throwaway etcd, see the restore drill below).**
 
```bash
EC='--endpoints=https://127.0.0.1:2379 --cacert=/etc/kubernetes/ssl/etcd/ca.crt --cert=/etc/kubernetes/ssl/etcd/server.crt --key=/etc/kubernetes/ssl/etcd/server.key'
ansible master1 -b -m shell -a "$KC -n kube-system exec etcd-master1 -- etcdctl $EC snapshot save /var/lib/etcd/snapshot-NAME.db"
ansible master1 -b -m fetch -a 'src=/var/lib/etcd/snapshot-NAME.db dest=/home/sadik/k8s-lab/backups/ flat=yes'
chmod 600 ~/k8s-lab/backups/snapshot-NAME.db
ansible master1 -b -m shell -a '/usr/local/bin/etcdutl snapshot status /var/lib/etcd/snapshot-NAME.db -w table'
ansible master1 -b -m file -a 'path=/var/lib/etcd/snapshot-NAME.db state=absent'
```
 
`/var/lib/etcd` is the one path inside the pod that is mounted from the host, which is why the snapshot is written there. Copy it off the node and delete it from the data directory afterwards. The snapshot contains every Secret: never commit it. Baseline taken: `snapshot-pre-upgrade.db` (805 keys, revision 4675).
 
### HA tests (Verified)
 
Test 1, graceful loss of a node (here master1, which holds both the VIP and the etcd leader):
 
```powershell
Stop-VM -Name master1
```
```bash
ansible 'k8s_cluster:!master1' -b -m shell -a 'ip -4 addr | grep -c 192.168.50.10 || true'
ansible master2 -b -m shell -a '/usr/local/bin/kubectl --kubeconfig /etc/kubernetes/admin.conf --server https://k8s-api.poc.internal:8443 get nodes'
```
 
Result: VIP moved to master2, API reachable through the VIP, etcd elected a new leader (term 2 to 3), a 3-replica Deployment scheduled onto the remaining nodes and pods on different nodes got different pod subnets (Cilium works). `Start-VM -Name master1` brought the node back by itself with no election and caught up on etcd.
 
Test 2, hard power-off with a timing probe. Start this loop in WSL first:
 
```bash
while true; do printf '%s ' "$(date +%T)"; curl -sk -o /dev/null -w '%{http_code}\n' --max-time 2 https://192.168.50.10:8443/readyz || true; sleep 1; done | tee ~/k8s-lab/failover-test-1.log
```
 
Then in PowerShell `Get-Date -Format HH:mm:ss; Stop-VM -Name master1 -TurnOff`, wait 40 seconds, `Ctrl+C` the loop and run `grep -v ' 200$' ~/k8s-lab/failover-test-1.log`. Timeline from the logs:
 
| Time | Event |
|---|---|
| 17:44:19 | master1 powered off |
| 17:44:23 | keepalived on master2: MASTER (about 4 s) |
| 17:44:35 | HAProxy on master2: master1 DOWN (about 16 s after power-off) |
 
API disturbance was about 14 to 18 s (probe spacing is coarse). Most of it is the HAProxy health check (`inter 3s fall 3` plus the last 3 s timeout). The HAProxy log also showed `18 sessions active` at the moment of DOWN, which suggests sessions to the dead backend are not closed. The later config adds `on-marked-down shutdown-sessions` for this (Test 3).
 
Test 3, the same hard power-off after the HAProxy check was changed to HTTPS `/readyz` (cluster on 1.36.4, probe loop as in Test 2, log `failover-test-2.log`, run 2026-12-01):
 
| Time | Event |
|---|---|
| 16:12:20 | master1 (VIP holder) powered off, last probe `200` |
| 16:12:21 to 16:12:29 | five failed probes (`000`, probe spacing about 2 s while failing) |
| 16:12:30 | `200` again |
 
Outage about 9 to 10 s (was about 14 to 18 s with the TCP check). This is **one run** with coarse probes, so read it as plus or minus 2 s. The split between keepalived moving the VIP and HAProxy marking the dead backend DOWN was not measured this time (needs the keepalived and haproxy journals). After `Start-VM -Name master1`: three nodes `Ready`, VIP back on master1 (preemption), etcd with three members, one leader, no learner, `ERRORS` empty, RAFT INDEX equal on all three.
 
### Upgrade 1.35.8 to 1.36.4
 
**Verified.** 53 min 20 s for three control-plane nodes, all `failed=0`, nodes `Ready` on v1.36.4, pods `Running`, etcd healthy afterwards.
 
Kubespray v2.32.0 supports Kubernetes up to 1.36.4 (kubelet, kubeadm and kubectl checksums stop there), and one minor version per run. A newer patch release needs a newer Kubespray tag (Section 10).
 
Procedure:
 
1. Fresh etcd snapshot and a powered-off checkpoint (both above).
2. Set `kube_version: "1.36.4"` in `inventory/group_vars/k8s_cluster/zz-poc-overrides.yml`.
3. In tmux, from `~/k8s-lab/kubespray`:
```bash
ansible-playbook -i ~/k8s-lab/k8s-poc/inventory/hosts.yaml upgrade-cluster.yml -b -e '{"upgrade_node_confirm": true}' 2>&1 | tee ~/k8s-lab/upgrade-run-N.log
```
 
4. Verify as in Section 6, then repeat the HA test once on the new version (Test 3).
Notes from the real run:
 
- `upgrade_node_confirm` must be a JSON boolean. `-e upgrade_node_confirm=true` passes the **string** `"true"` and the play fails its type check.
- With the confirm flag the play pauses before each node. Through `tee` the prompt text is not visible. If the log is silent and `pstree -ap` shows no `ssh` child under `ansible-playbook`, it is waiting: press Enter in that terminal.
- What Kubespray does: downloads the new binaries and images first, then upgrades the control plane one node at a time (`serial`). Per node: cordon and drain, `kubeadm upgrade apply` on the first control-plane node, `kubeadm upgrade node` on the others, kubelet restart, uncordon.
- Versions after the upgrade (as resolved by Kubespray v2.32.0): Kubernetes 1.36.4, CoreDNS 1.14.2 (was 1.12.4), etcd 3.6.14, Cilium 1.20.2, containerd 2.3.5, nodelocaldns 1.25.0.
API disturbance during the upgrade (finding, with the TCP health check):
 
- A probe against the VIP showed intermittent errors (`000` and `500`) for about 106 to 151 s **per node**, and they ended exactly when HAProxy marked that node DOWN.
- Cause: the Layer4 check succeeds as soon as `kube-apiserver` is listening, even though it is not ready yet, so HAProxy kept sending requests to a node that could not serve them.
- Fix: `option httpchk` with `GET /readyz` expecting 200, `check-ssl verify none`, `inter 2s fall 2 rise 2`, `on-marked-down shutdown-sessions` (see Section 3). Applied with `playbooks/lb.yml`, one node at a time; every node returns 200 on `/readyz`.
- A complete upgrade **with** the new check has **not been re-run**. Test 3 only shows the faster failure detection.
### Certificates
 
**Verified.** On the nodes use the full path (`sudo` does not have `/usr/local/bin` on its PATH):
 
```bash
ansible master1 -b -m shell -a '/usr/local/bin/kubeadm certs check-expiration'
```
 
Findings:
 
- Right after the upgrade every leaf certificate had 364 days left (`kubeadm upgrade` renews them) and the three CAs about 9 years. A cluster that is upgraded at least once a year therefore never lets them expire; a cluster nobody touches stops working after a year.
- Kubespray can renew by itself: `auto_renew_certificates` (default `false`, `roles/kubernetes/control-plane/defaults/main/main.yml`). When true it installs a systemd timer with `auto_renew_certificates_systemd_calendar: "Mon *-*-1,2,3,4,5,6,7 03:00:00"` (first Monday of each month, 03:00). Not enabled here. Read `k8s-certs-renew.sh.j2` before enabling it, to see whether it also restarts the control plane.
- The warning about `clusterDNS ... [169.254.25.10]` is harmless: the cluster uses node-local DNS cache.
Manual renew drill on one node (master3, which never holds the VIP). Renewing writes new files, but the running processes keep the old certificates in memory until they restart:
 
```bash
ansible master3 -b -m shell -a '/usr/local/bin/kubeadm certs renew all'
ansible master3 -b -m shell -a 'mkdir -p /root/manifests-hold && mv /etc/kubernetes/manifests/*.yaml /root/manifests-hold/ && sleep 30 && mv /root/manifests-hold/*.yaml /etc/kubernetes/manifests/'
ansible master3 -b -m shell -a '/usr/local/bin/crictl ps | grep -E "etcd|kube-apiserver|kube-scheduler|kube-controller"'
echo | openssl s_client -connect 192.168.50.13:6443 2>/dev/null | openssl x509 -noout -serial -enddate
```
 
Result: serial and expiry of `apiserver.crt` changed, all four control-plane containers were recreated (`CREATED` a few minutes ago) and the apiserver served the new serial. Notes:
 
- Renew has to run on **every** control-plane node.
- `MISSING! certificate ... super-admin` is harmless: `super-admin.conf` exists only on the node where `kubeadm init` ran (master1).
- Do not judge a restart from `kubectl get pods`: for static pods the AGE and RESTARTS columns belong to a mirror object that survives container restarts. Use `crictl ps` (CREATED) or the certificate the port actually serves.
- This manifest-moving restart is the standard static pod trick, run here with a 30 s hold.
### Drain and PodDisruptionBudget
 
**Verified.** Setup: Deployment with 3 replicas (one per node), NodePort service on 30081, PDB `minAvailable: 2`. A probe against `http://192.168.50.11:30081` ran during the drain.
 
```bash
kubectl drain master3 --ignore-daemonsets --delete-emptydir-data --timeout=120s
```
 
- `minAvailable: 2`: drain succeeded in seconds, the evicted pod was recreated on another node in 2 s, and the probe saw 54 s of `200` with no failure (the new pod's creation time was inside the probe window).
- `minAvailable: 3` (zero allowed disruptions): the same drain on master2 kept printing `Cannot evict pod as it would violate the pod's disruption budget` and ended with `global timeout reached: 30s`. Other pods (coredns, cilium-operator, a test Deployment) were evicted, only the protected pod blocked, and **master2 stayed cordoned**. Lowering `minAvailable` to 2 let the next drain finish; then `kubectl uncordon master2`.
Why this matters for upgrades: Kubespray drains every node before upgrading it, with `drain_timeout: 360s` and `drain_retries: 3` (`roles/upgrade/pre-upgrade/defaults/main.yml`). A PDB with no allowed disruptions stalls the upgrade for roughly 3 x 6 minutes on that node and then fails, leaving the node cordoned. Check before every upgrade:
 
```bash
kubectl get pdb -A -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name,ALLOWED:.status.disruptionsAllowed
```
 
Every line with `0` in the last column has to be fixed first.
 
### etcd restore drill
 
**Verified: a snapshot restores into a throwaway single-member etcd and returns deleted data. Not run: recovery of the live three-member cluster.**
 
1. Create a marker, snapshot, delete the marker (the live cluster no longer has it):
```bash
kubectl create configmap restore-marker -n default --from-literal=state=before-snapshot
# snapshot save, fetch, remove from node: same commands as "etcd snapshot" above, file name snapshot-drill.db
kubectl delete configmap restore-marker
```
 
2. Restore in WSL with the same etcd version as the cluster (3.6.14), checksum verified against the official `SHA256SUMS`:
```bash
mkdir -p ~/k8s-lab/etcd-drill && cd ~/k8s-lab/etcd-drill
V=v3.6.14
curl -fLO https://github.com/etcd-io/etcd/releases/download/$V/etcd-$V-linux-amd64.tar.gz
curl -fLO https://github.com/etcd-io/etcd/releases/download/$V/SHA256SUMS
sha256sum --ignore-missing -c SHA256SUMS
tar xzf etcd-$V-linux-amd64.tar.gz
export PATH=$PWD/etcd-$V-linux-amd64:$PATH
 
etcdutl snapshot restore ~/k8s-lab/backups/snapshot-drill.db --data-dir ~/k8s-lab/etcd-drill/data \
  --name drill --initial-cluster drill=http://127.0.0.1:23800 --initial-advertise-peer-urls http://127.0.0.1:23800
 
etcd --name drill --data-dir ~/k8s-lab/etcd-drill/data \
  --listen-client-urls http://127.0.0.1:23790 --advertise-client-urls http://127.0.0.1:23790 \
  --listen-peer-urls http://127.0.0.1:23800 --initial-advertise-peer-urls http://127.0.0.1:23800 \
  --initial-cluster drill=http://127.0.0.1:23800 > etcd.log 2>&1 &
etcdctl --endpoints=http://127.0.0.1:23790 endpoint health
etcdctl --endpoints=http://127.0.0.1:23790 get /registry/configmaps/default/restore-marker --keys-only
```
 
Result: healthy, the marker key was present (608 keys under `/registry/`). Restore trims the old membership and creates a new single-member cluster, hence the new name and peer address. Use `--keys-only`: the snapshot holds every Secret. Clean up with `pkill -f "etcd --name drill"` and `rm -rf ~/k8s-lab/etcd-drill/data`.
 
### Two nodes down (quorum loss)
 
**Verified**, with an unplanned finding about host RAM. Workload: Deployment `web` with 3 replicas and NodePort 30082. Probe in WSL, one line per second:
 
```bash
while true; do
  t=$(date +%T)
  a=$(curl -sk -o /dev/null -m 2 -w '%{http_code}' https://192.168.50.10:8443/readyz)
  b=$(curl -s -o /dev/null -m 2 -w '%{http_code}' http://192.168.50.11:30082)
  echo "$t vip_readyz=$a nodeport=$b"; sleep 1
done | tee ~/k8s-lab/quorum-test-N.log
```
 
Then `Get-Date -Format HH:mm:ss; Stop-VM -Name master2,master3 -TurnOff` with master1 (VIP holder) as the survivor.
 
| Time | Event |
|---|---|
| 17:16:45 | master2 and master3 powered off |
| 17:16:46 | VIP `/readyz` fails (`000`) and stays failing |
| 17:22:04 | on master1: `etcdctl endpoint health` says `unhealthy: failed to commit proposal: context deadline exceeded` (no quorum) |
| 17:22:15 | `Start-VM`: master2 failed with `Not enough memory`, master3 started |
| about 17:23 | `kubectl get nodes` works through the VIP again, etcd raft term 6 to 7, master1 leader |
| 17:40 | master2 started later: three nodes `Ready`, three etcd members, equal RAFT INDEX 129293, one leader |
 
Findings:
 
- With two of three etcd members gone the API was unavailable for about 6 minutes (until quorum returned). This is by design: no quorum, no writes.
- The NodePort answered about one request in three. The surviving pod was one of three; the API could not update the Service endpoints, so kube-proxy kept routing to the dead pods. Running workloads survive, but they do not heal themselves, so applications need client-side retries and timeouts.
- `kubectl` on the masters also failed: `/etc/kubernetes/admin.conf` there points at `https://k8s-api.poc.internal:8443` (the VIP).
- One returning node was enough: quorum came back within about 45 s of the power-on (plus or minus 15 s; the probe was stopped before the exact recovery).
- The exact first-recovery second is not in the log, because the probe was stopped early.
- A hard off of VMs can leave the host unable to give the RAM back: see Section 8 (`Not enough memory`).
## 8. Troubleshooting (every problem hit so far)
 
| Symptom | Cause | Fix |
|---|---|---|
| `No inventory was parsed` | wrong directory, `ansible.cfg` not read | run from `~/k8s-lab/k8s-poc` |
| `ssh` or `ansible` fails in PowerShell (key not found) | Ansible and key live in WSL | use WSL; PowerShell only for Hyper-V |
| `code .` not found in WSL | Windows VS Code not on WSL PATH | add the VS Code `bin` path to `~/.bashrc` |
| Password prompt on every Ansible run | no passwordless sudo yet | run `bootstrap-sudo.yml -K` once |
| HAProxy backends DOWN with `Permission denied` | SELinux blocks outbound 6443 | boolean `haproxy_connect_any` (set by the haproxy role) |
| Backends DOWN with `Connection refused` | no apiserver yet | expected before `cluster.yml` |
| Preflight: `kube_owner ... cilium requires root` | Kubespray default is `kube` | `kube_owner: root` in `zz-poc-overrides.yml` |
| A task hangs for 20+ minutes, then UNREACHABLE | stalled download | check `rx_bytes`, `Ctrl+C`, run again (use tmux) |
| `Create kubeadm token`: `lookup k8s-api.poc.internal ... no such host` | name not resolvable | `playbooks/api-dns.yml` |
| `Wait for new control plane nodes to be Ready` fails, nodes `NotReady` (`cni plugin not initialized`) | re-running on top of a run that failed after `kubeadm init` (the wait only happens when kubeadm already ran, and Cilium comes in a later play) | `reset.yml`, then a clean `cluster.yml` |
| `kubectl: command not found` through `ansible -b` | `/usr/local/bin` not in sudo PATH | use `/usr/local/bin/kubectl` |
| `etcdctl`: `no such file` for certificates | wrong path inside the pod | use `/etc/kubernetes/ssl/etcd/*` |
| Ad-hoc `grep -c` shows `FAILED` with `0` | `grep -c` exit code 1 on zero matches | append `|| true` |
| Previous run log is empty | `tee` truncated it when the command was pasted again | unique log name per run; do not re-paste old command blocks |
| `git commit`: author identity unknown | not configured | `git config --global user.name` and `user.email` |
| SSH to a clone warns about changed host key | host keys regenerated | `ssh-keygen -R <ip>` in WSL |
| `upgrade-cluster.yml` fails right away on `upgrade_node_confirm` | passed as a string (`=true`) | `-e '{"upgrade_node_confirm": true}'` |
| Upgrade log silent for minutes, nothing running | waiting for the per-node confirm, prompt hidden by `tee` | press Enter (check `pstree -ap`, no `ssh` child) |
| `ansible: command not found` in a new terminal or tmux window | venv not active | `source ~/k8s-lab/kubespray-venv/bin/activate` |
| `kubectl` from WSL: `lookup k8s-api.poc.internal ... no such host` | name only exists in the nodes' `/etc/hosts` | `kubectl config set-cluster cluster.local --server=https://192.168.50.10:8443` |
| `kubectl config set-cluster NAME ...` appears to do nothing | `NAME` is a placeholder, a new cluster entry was created | use the real name `cluster.local`; delete the stray one with `delete-cluster NAME` |
| API errors (`000`, `500`) through the VIP for 1 to 2 minutes while a node upgrades | TCP health check passes before the apiserver is ready | HTTPS `/readyz` health check (Section 3) |
| SSH asks for a password | key not specified | `~/.ssh/config` blocks (Section 7) |
| `Start-VM`: `Not enough memory in the system to start the virtual machine` | the host gave the RAM of the stopped VM to other programs (3 VMs x 3 GB on a 16 GB laptop) | check `FreePhysicalMemory`, close large programs, retry; last resort `wsl --shutdown` |
| `kubectl drain` stops with `Cannot evict pod ... violate the pod's disruption budget` | PDB with zero allowed disruptions | fix the PDB (or scale the workload), then drain again; the node is left cordoned in the meantime |
| `kubeadm certs renew` says `MISSING ... super-admin` | `super-admin.conf` exists only on the first control-plane node | harmless on the other nodes |
| after `kubeadm certs renew` pods look not restarted | `kubectl` shows the mirror object of a static pod, not the container | judge by `crictl ps` CREATED or the served certificate |
| `kubectl` on a master hangs while the VIP is down | `admin.conf` there points at the VIP | wait for the VIP or use `--server https://127.0.0.1:6443` (needs a working etcd) |
| `crictl exec ... etcdctl ... unhealthy ... context deadline exceeded` | etcd has no quorum | start another control-plane node |
 
## 9. Deviations from a real production setup and open items
 
Deviations (decided on purpose, document them in the PoC conclusions):
 
- HAProxy and keepalived co-located on the masters, no dedicated LB nodes.
- Masters are schedulable workers and untainted (no spare RAM for worker VMs).
- Kubespray default `preinstall_selinux_state: permissive` switches the nodes to permissive (check with `getenforce`); firewalld is disabled.
- Passwordless sudo (`NOPASSWD: ALL`) for the automation user; root password `root`; no VRRP authentication.
- HAProxy health check was a plain TCP check at first and is an HTTPS `/readyz` check now (Section 7). A fresh bootstrap with the new check has not been run.
- etcd in kubeadm mode is not covered by Kubespray CI on Oracle Linux 9 with Cilium; here it works.
- Cilium runs next to kube-proxy (Kubespray default), not as a kube-proxy replacement.
- Certificate auto-renew (`auto_renew_certificates`) is off (Kubespray default); renewal here happens through `kubeadm upgrade` or by hand.
- The lab is limited by host RAM (3 VMs x 3 GB on a 16 GB laptop plus WSL): a stopped VM may fail to start.
- Component versions are those Kubespray v2.32.0 resolves, not hand-picked: compare them with your target list in your private notes, not in this repo.
Done: etcd snapshot and restore drill, powered-off checkpoint and cold start, rolling upgrade to 1.36.4, health check tuning and hard power-off retest, kubectl from WSL, certificate check and renew drill, drain with PodDisruptionBudget, two nodes down and recovery.
 
Open items and ideas (**Not yet run**):
 
1. Fresh bootstrap (`reset.yml` plus `cluster.yml`) with the new HAProxy `/readyz` check.
2. Complete upgrade re-run from `cluster-1.35.8-ready` with the new check, to compare the API disturbance with the 106 to 151 s seen before.
3. Kubespray tag upgrade rehearsal (Section 10).
4. Recovery of the live three-member etcd cluster from a snapshot (the restore drill only covered a throwaway etcd).
5. Decide on `auto_renew_certificates` and read `k8s-certs-renew.sh.j2` first.
6. Automating VM creation. The checkpoint `clean-os` is the starting point for a golden image; it needs a seal step (install cloud-init, remove SSH host keys and `machine-id`, generic user) and `Optimize-VHD`. The disk chain of master1 is about 18.4 GB (base `k8s-base.vhdx` 9.19 GB plus three differencing disks), so the image never goes into git: keep the recipe and a checksum in the repo.
7. Cleanup when finished: delete the checkpoints, the `nginx-demo` test Deployment, `~/k8s-lab/backups/snapshot-drill.db`, the old `rke2-api` line in `/etc/hosts` if present, and restore the Windows sleep settings.
## 10. Managing Kubespray itself
 
Kubespray is only an installer. A running cluster does not depend on the `~/k8s-lab/kubespray` directory, so changing that directory does not touch the cluster. You need it again only when you change something.
 
- Pin a **tag** (`v2.32.0`), never `master`, so a run next month uses the same code. The tag decides the supported Kubernetes range and the default component versions.
- Kubespray's own upgrade notes say not to skip releases (upgrade one tag at a time) and to review the changes between the sample inventory and your own inventory when upgrading.
- Before moving to a new tag, read the differences first:
```bash
cd ~/k8s-lab/kubespray
git fetch --tags
git tag -l 'v2.3*' | sort -V | tail
git diff --stat v2.32.0 <new-tag> -- inventory/sample roles/kubespray_defaults
git diff v2.32.0 <new-tag> -- roles/download/defaults
```
 
- A new tag can change default component versions (etcd, containerd, Cilium, CoreDNS) and rename variables. Our overrides pin only what is needed, so a changed default is applied silently. Pin a component only to a version that has a checksum in Kubespray's list, otherwise the download fails.
- Rehearse on a restored checkpoint first. `--check` is not reliable with Kubespray, because many tasks depend on the result of earlier tasks.
- Recreate the venv (`pip install -r requirements.txt` from the new tag) when the tag changes, because the required Ansible version changes with it.
 