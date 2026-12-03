# Day-2 operations

Run on the control node (lab: WSL). Start every new terminal with:

```bash
cd ~/k8s-kubespray/k8s-ha-cluster
T=ha                                                    # your topology
unset $(cat config/settings.env config/settings.local.env "topologies/$T.env" 2>/dev/null | sed -n 's/^\([A-Za-z_][A-Za-z0-9_]*\)=.*/\1/p')
source scripts/lib/load-config.sh && load_config . "$T"
source "$KUBESPRAY_VENV/bin/activate"
source "ansible/inventory/$T/cluster.env" && export KUBECONFIG="$CLUSTER_KUBECONFIG"
ETCD='--cacert=/etc/kubernetes/ssl/etcd/ca.crt --cert=/etc/kubernetes/ssl/etcd/server.crt --key=/etc/kubernetes/ssl/etcd/server.key'
```

## Health

```bash
scripts/cluster-test.sh "$T"
kubectl -n kube-system exec "etcd-$FIRST_MASTER" -- etcdctl $ETCD endpoint status --cluster -w table
```

## etcd snapshot

The file contains every Secret: protect it, copy it off the cluster, never commit it.

```bash
S=snapshot-$(date +%Y%m%d-%H%M).db
mkdir -p ~/k8s-kubespray/backups && chmod 700 ~/k8s-kubespray/backups
kubectl -n kube-system exec "etcd-$FIRST_MASTER" -- etcdctl --endpoints=https://127.0.0.1:2379 $ETCD snapshot save "/var/lib/etcd/$S"
ansible "$FIRST_MASTER" -i "$INVENTORY" -b -m fetch -a "src=/var/lib/etcd/$S dest=$HOME/k8s-kubespray/backups/ flat=yes" && chmod 600 ~/k8s-kubespray/backups/"$S"
ansible "$FIRST_MASTER" -i "$INVENTORY" -b -m command -a "/usr/local/bin/etcdutl snapshot status /var/lib/etcd/$S -w table"
ansible "$FIRST_MASTER" -i "$INVENTORY" -b -m file -a "path=/var/lib/etcd/$S state=absent"
```

### Restore drill (throwaway etcd only)

Proven once on the first lab cluster: a snapshot restored into a single temporary etcd and returned a deleted object.
**Restoring a live 3-member cluster has never been tested.**
Use the etcd version of your cluster, in an empty folder:

```bash
etcdutl snapshot restore SNAPSHOT.db --data-dir ./drill-data --name drill \
  --initial-cluster drill=http://127.0.0.1:23800 --initial-advertise-peer-urls http://127.0.0.1:23800
etcd --name drill --data-dir ./drill-data --listen-client-urls http://127.0.0.1:23790 --advertise-client-urls http://127.0.0.1:23790 \
  --listen-peer-urls http://127.0.0.1:23800 --initial-advertise-peer-urls http://127.0.0.1:23800 --initial-cluster drill=http://127.0.0.1:23800 > etcd.log 2>&1 &
etcdctl --endpoints=http://127.0.0.1:23790 get /registry/namespaces/default --keys-only
```

## Upgrade

One Kubernetes minor version per run, to a version the new Kubespray tag supports. **There is no downgrade.**

1. `scripts/cluster-test.sh "$T"` must show `failed: 0`; take an etcd snapshot.
2. No PodDisruptionBudget may allow zero disruptions (it blocks the drain and leaves the node cordoned):
   `kubectl get pdb -A -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name,ALLOWED:.status.disruptionsAllowed`
3. Every node needs free RAM to take over the pods of a drained node.
4. Change `KUBESPRAY_VERSION` and `KUBE_VERSION`, run the terminal setup above again, then check out the tag, rebuild the venv and regenerate the inventory:

```bash
git -C "$KUBESPRAY_DIR" fetch --tags -q && git -C "$KUBESPRAY_DIR" checkout -q "$KUBESPRAY_VERSION" && git -C "$KUBESPRAY_DIR" describe --tags
python3 -m venv --clear "$KUBESPRAY_VENV" && source "$KUBESPRAY_VENV/bin/activate"
pip install -q -U pip && pip install -q -r "$KUBESPRAY_DIR/requirements.txt"
scripts/gen-inventory.sh "$T" && source "ansible/inventory/$T/cluster.env"
```

5. In a second terminal run the probe: `tests/restart/probe.sh "$API_URL/readyz" <application URLs>`.
6. Upgrade, one node at a time (press `Enter` before each node):

```bash
mkdir -p ~/k8s-kubespray/logs && cd "$KUBESPRAY_DIR"
ansible-playbook -i "$INVENTORY" upgrade-cluster.yml -b -e '{"upgrade_node_confirm": true}' 2>&1 | tee ~/k8s-kubespray/logs/upgrade-$T-$(date +%Y%m%d-%H%M).log
```

7. Update `kubectl`, fetch `admin.conf` again, run `scripts/cluster-test.sh "$T"`.

The lab version of these steps, with a test workload, is `lab-hyperv.md` step 4.

## Drain a node for maintenance

```bash
kubectl drain NODE --ignore-daemonsets --delete-emptydir-data --timeout=300s
# ... maintenance ...
kubectl uncordon NODE
```

## Certificates

```bash
ansible kube_control_plane -i "$INVENTORY" -b -m command -a '/usr/local/bin/kubeadm certs check-expiration'
```

Leaf certificates last one year; `kubeadm upgrade` renews them. A cluster that nobody upgrades stops working after a year.
Manual renewal (`kubeadm certs renew all`) must run on **every** master, and the control-plane containers must be restarted afterwards.
Kubespray can renew automatically (`auto_renew_certificates`, off by default).

## Losing masters

With 3 masters, one may fail. With two down there is no etcd quorum: the API stops until one returns
(running pods keep running but are not repaired, and Services may still send traffic to dead pods).
On a master, `admin.conf` points at the VIP; during an outage use `--server https://127.0.0.1:6443`.
