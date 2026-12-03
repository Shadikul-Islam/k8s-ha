# Production HA cluster on ready VMs (3 masters + workers, own data centre)

For Oracle Linux 9 VMs that already exist. No VM or image creation, no Windows.
For 1 master + 1 worker use `production-single.md`.

**What is proven:** the same inventory generator, playbooks and test script built and upgraded a 3-master cluster on the laptop lab (`test-results.md`).
**What is not:** this document as written has **not been run on production VMs**. Rehearse it on staging VMs first.

## 1. What you need

| Item | Requirement |
|---|---|
| Control node | one Linux machine that can SSH to all nodes (tested: Ubuntu 24.04). Not a cluster member |
| Masters | 3 (odd number: etcd quorum). Suggested at least 4 vCPU, 8 GB RAM, SSD for etcd. 2.5 GB was too tight in the lab |
| Workers | as the workload needs. With workers listed, masters do not run normal pods |
| OS | Oracle Linux 9, same minor version on all nodes, unique hostname, `machine-id` and static IP |
| Network | all nodes in one L2 subnet; one **free IP** there for the API virtual IP; VRRP (unicast) allowed between masters |
| Access | a login user with SSH key and sudo |
| Internet | nodes and control node download packages, binaries and images. Offline or proxy setups are **not covered** here |
| Time | chrony synchronised on all nodes |

Ask the network team before you start: the free VIP, a free VRRP router id on that segment, and that the pod and service subnets do not overlap anything routed in your company.

This design is for your own data centre. In public clouds a keepalived VIP usually does not work; use the provider's load balancer instead (not supported by these scripts yet).

## 2. Control node setup

```bash
sudo apt-get update && sudo apt-get install -y openssh-client git python3-venv python3-pip curl
mkdir -p ~/k8s-kubespray && cd ~/k8s-kubespray
git clone https://github.com/shadikul-islam/k8s-ha-cluster
cd k8s-ha-cluster
```

## 3. Describe your cluster

```bash
cp -n config/settings.env.example      config/settings.env           # defaults and versions
cp topologies/prod-ha.conf.example     topologies/prod-ha.conf       # node names, roles, IPs
cp topologies/prod-ha.env.example      topologies/prod-ha.env        # user, SSH key, VIP, API name, subnets
cp topologies/prod-ha.vars.yml.example topologies/prod-ha.vars.yml   # optional: encryption, audit, metrics
nano topologies/prod-ha.conf
nano topologies/prod-ha.env
nano topologies/prod-ha.vars.yml
```

Versions (`KUBESPRAY_VERSION`, `KUBE_VERSION`) come from `config/settings.env`; override them in `prod-ha.env` to pin production separately.
Your `prod*` files are git-ignored. To version them, use a **private** repository and remove those lines from `.gitignore`.
Do not use `config/settings.local.env` for cluster values: it overrides every topology.

## 4. SSH key and Kubespray

```bash
T=prod-ha
unset $(cat config/settings.env config/settings.local.env "topologies/$T.env" 2>/dev/null | sed -n 's/^\([A-Za-z_][A-Za-z0-9_]*\)=.*/\1/p')
source scripts/lib/load-config.sh && load_config . "$T"
KEY="${SSH_PUBKEY_FILE%.pub}"
[ -f "$KEY" ] || ssh-keygen -t ed25519 -f "$KEY" -C k8s-control        # set a passphrase and use ssh-agent
for ip in $(awk '!/^#/ && NF>=3 {print $3}' "topologies/$T.conf"); do ssh-copy-id -i "$SSH_PUBKEY_FILE" "$VM_USER@$ip"; done
[ -d "$KUBESPRAY_DIR" ] || git clone https://github.com/kubernetes-sigs/kubespray.git "$KUBESPRAY_DIR"
git -C "$KUBESPRAY_DIR" checkout -q "$KUBESPRAY_VERSION" && git -C "$KUBESPRAY_DIR" describe --tags
python3 -m venv --clear "$KUBESPRAY_VENV" && source "$KUBESPRAY_VENV/bin/activate"
pip install -q -U pip && pip install -q -r "$KUBESPRAY_DIR/requirements.txt"
cd /tmp && curl -fLO "https://dl.k8s.io/release/v$KUBE_VERSION/bin/linux/amd64/kubectl" && curl -fLO "https://dl.k8s.io/release/v$KUBE_VERSION/bin/linux/amd64/kubectl.sha256"
echo "$(cat kubectl.sha256)  kubectl" | sha256sum --check && sudo install -m 0755 kubectl /usr/local/bin/kubectl
cd ~/k8s-kubespray/k8s-ha-cluster
```

## 5. Inventory and pre-flight

```bash
scripts/gen-inventory.sh "$T" && source "ansible/inventory/$T/cluster.env"
ansible-playbook -i "$INVENTORY" ansible/playbooks/bootstrap-sudo.yml -K     # only if sudo still asks for a password; check your policy first
ansible all -i "$INVENTORY" -m ping
ansible all -i "$INVENTORY" -b -m shell -a 'hostname; cat /etc/oracle-release; uname -r; nproc; free -h; df -h / /var; echo firewalld=$(systemctl is-active firewalld) chronyd=$(systemctl is-active chronyd); getenforce; swapon --show; ip -br -4 a; curl -sI -m 10 https://registry.k8s.io | head -1'
ping -c 3 "$API_VIP"                                                          # must get NO answer (the VIP is still free)
```

Stop and fix before continuing if: a node does not answer, hostnames differ from the topology, time is not synchronised, `/var` is small, or the VIP answers.

**firewalld:** Kubespray does not manage it. Either disable it, if your policy allows (`ansible all -i "$INVENTORY" -b -m systemd -a 'name=firewalld state=stopped enabled=false'`),
or open at least: 6443, 8443, 2379-2380, 10250, 10257, 10259/tcp, VRRP between masters, Cilium 4240/tcp and 8472/udp, NodePorts 30000-32767.
Running with firewalld enabled has **not been tested**.

**SELinux:** Kubespray switches nodes to permissive by default. Decide whether that is acceptable.

## 6. Load balancer (2+ masters)

```bash
ansible-playbook -i "$INVENTORY" ansible/playbooks/lb.yml && ansible-playbook -i "$INVENTORY" ansible/playbooks/api-dns.yml     # failed=0
```

Also create a real DNS record `API_FQDN -> API_VIP`, so that people and tools outside the nodes can use the name.

## 7. Build the cluster

Run it from the control node's console or inside `screen`, so that a lost connection does not stop it: closing the terminal stops the run.

```bash
mkdir -p ~/k8s-kubespray/logs && cd "$KUBESPRAY_DIR"
ansible-playbook -i "$INVENTORY" cluster.yml -b 2>&1 | tee ~/k8s-kubespray/logs/cluster-$T-$(date +%Y%m%d-%H%M).log     # PLAY RECAP: failed=0
cd ~/k8s-kubespray/k8s-ha-cluster
```

## 8. kubectl and acceptance test

```bash
mkdir -p ~/.kube
ansible "$FIRST_MASTER" -i "$INVENTORY" -b -m fetch -a "src=/etc/kubernetes/admin.conf dest=$CLUSTER_KUBECONFIG flat=yes" && chmod 600 "$CLUSTER_KUBECONFIG"
export KUBECONFIG="$CLUSTER_KUBECONFIG"
kubectl config set-cluster "$KUBE_CLUSTER_NAME" --server="$API_URL"
kubectl get nodes -o wide
scripts/cluster-test.sh "$T"                                                  # failed: 0
```

`admin.conf` is full cluster admin: keep it on the control node only and give people their own accounts.
Private registry: point `TEST_IMAGE_WEB` / `TEST_IMAGE_TOOL` at your copies.

## 9. Before real workload

Passing the test is not "production ready". Work through `test-checklist.md`, at least:

- [ ] one master hard powered off, and a full cold start: the cluster recovers by itself
- [ ] automatic etcd snapshots, copied off the cluster, and a practised restore (`operations.md`)
- [ ] secret encryption at rest and API audit log, if policy requires
- [ ] monitoring, alerting, log collection
- [ ] StorageClass, Ingress / load balancer for applications (none is installed by default)
- [ ] certificate expiry owner and date
- [ ] resource requests and PodDisruptionBudgets for applications
- [ ] load test

## 10. Upgrade

One Kubernetes minor version per run, to a version the new Kubespray tag supports. **There is no downgrade.** Rehearse every version step on staging first.
One node at a time; with enough free capacity and correct application replicas, the cluster stays available.

**Terminal setup** (new terminal or tab):

```bash
cd ~/k8s-kubespray/k8s-ha-cluster
T=prod-ha
unset $(cat config/settings.env config/settings.local.env "topologies/$T.env" 2>/dev/null | sed -n 's/^\([A-Za-z_][A-Za-z0-9_]*\)=.*/\1/p')
source scripts/lib/load-config.sh && load_config . "$T"
source "$KUBESPRAY_VENV/bin/activate"
source "ansible/inventory/$T/cluster.env" && export KUBECONFIG="$CLUSTER_KUBECONFIG"
```

1. `scripts/cluster-test.sh "$T"` must show `failed: 0`; take an etcd snapshot (`operations.md`) and copy it off the cluster.
2. No PodDisruptionBudget may allow zero disruptions (it blocks the drain and leaves the node cordoned):
   `kubectl get pdb -A -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name,ALLOWED:.status.disruptionsAllowed`
3. Every node needs free RAM to take over the pods of a drained node.
4. Change `KUBESPRAY_VERSION` and `KUBE_VERSION` (in `config/settings.env`, or in `topologies/prod-ha.env` if you pinned them there), run the terminal setup again, then:

```bash
git -C "$KUBESPRAY_DIR" fetch --tags -q && git -C "$KUBESPRAY_DIR" checkout -q "$KUBESPRAY_VERSION" && git -C "$KUBESPRAY_DIR" describe --tags
python3 -m venv --clear "$KUBESPRAY_VENV" && source "$KUBESPRAY_VENV/bin/activate"
pip install -q -U pip && pip install -q -r "$KUBESPRAY_DIR/requirements.txt"
scripts/gen-inventory.sh "$T" && source "ansible/inventory/$T/cluster.env"
ansible all -i "$INVENTORY" -m ping
```

5. In a **second terminal tab** (run the terminal setup there too) watch availability; add your application URLs: `tests/restart/probe.sh "$API_URL/readyz"`
6. In the first terminal upgrade, one node at a time (press `Enter` before each node). Do not close it while it runs:

```bash
mkdir -p ~/k8s-kubespray/logs && cd "$KUBESPRAY_DIR"
ansible-playbook -i "$INVENTORY" upgrade-cluster.yml -b -e '{"upgrade_node_confirm": true}' 2>&1 | tee ~/k8s-kubespray/logs/upgrade-$T-$(date +%Y%m%d-%H%M).log    # PLAY RECAP: failed=0
```

7. Stop the probe (`Ctrl+C`), then update `kubectl`, fetch `admin.conf` again and test:

```bash
cd /tmp && curl -fLO "https://dl.k8s.io/release/v$KUBE_VERSION/bin/linux/amd64/kubectl" && curl -fLO "https://dl.k8s.io/release/v$KUBE_VERSION/bin/linux/amd64/kubectl.sha256"
echo "$(cat kubectl.sha256)  kubectl" | sha256sum --check && sudo install -m 0755 kubectl /usr/local/bin/kubectl
cd ~/k8s-kubespray/k8s-ha-cluster && ansible "$FIRST_MASTER" -i "$INVENTORY" -b -m fetch -a "src=/etc/kubernetes/admin.conf dest=$CLUSTER_KUBECONFIG flat=yes" && chmod 600 "$CLUSTER_KUBECONFIG"
kubectl config set-cluster "$KUBE_CLUSTER_NAME" --server="$API_URL"
kubectl version && kubectl get nodes -o wide
scripts/cluster-test.sh "$T"
```

## 11. Removal

Removing a cluster (`reset.yml`) **destroys all cluster data**; never run it against the wrong inventory.
