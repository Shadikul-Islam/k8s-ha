# PoC results: 3-node multi-master Kubernetes (Hyper-V + Kubespray)
 
Last updated: 2026-12-01. How to rebuild and operate everything is in `README.md`. This file records **what was tested, what was measured, and what is still open**. Status values: **Verified** (run on this setup) and **Not yet run**.
 
Setup in one line: three Oracle Linux 9.9 VMs (2 vCPU, 3 GB RAM, 25 GB disk) on one Windows laptop, Kubespray v2.32.0 driven from WSL2, stacked etcd (kubeadm), HAProxy plus keepalived on the masters (VIP 192.168.50.10), Cilium.
 
## 1. Test log
 
| # | Test | Status | Result |
|---|---|---|---|
| 1 | Build the cluster from clean OS with `cluster.yml` | Verified | 20 min 48 s, all three nodes `failed=0` (Kubernetes 1.35.8) |
| 2 | `reset.yml` then a clean `cluster.yml` | Verified | reset about 5 min; a re-run on top of a failed run does not work, reset first (README Section 8) |
| 3 | API certificate contains VIP and API name | Verified | `openssl x509 ... subjectAltName` shows both |
| 4 | etcd health after build | Verified | 3 members, one leader, equal RAFT TERM, `ERRORS` empty |
| 5 | Graceful loss of the VIP and etcd-leader node | Verified | VIP moved to master2, API reachable, new etcd leader elected, 3-replica Deployment scheduled, Cilium pod networking worked; node rejoined by itself |
| 6 | Hard power-off of the VIP holder, TCP health check | Verified | API disturbance about 14 to 18 s (keepalived about 4 s, HAProxy detection the rest) |
| 7 | etcd snapshot save and inspect | Verified | 805 keys, revision 4675 (restore drill not run) |
| 8 | Powered-off checkpoint of all VMs and cold start | Verified | checkpoint `cluster-1.35.8-ready`; all nodes and pods healthy after start |
| 9 | Rolling upgrade 1.35.8 to 1.36.4 (`upgrade-cluster.yml`) | Verified | 53 min 20 s, all `failed=0`, nodes `Ready` on v1.36.4, etcd healthy |
| 10 | Test workload (nginx Deployment) around the upgrade | Verified (partly) | answered in the browser before the upgrade; all pods `Running` after it. Browser re-check after the upgrade is not recorded here |
| 11 | API availability during the upgrade (TCP check) | Verified (problem found) | intermittent `000` and `500` through the VIP for about 106 to 151 s per node |
| 12 | HAProxy HTTPS `/readyz` check rolled out to all masters | Verified | every node returns 200 on `/readyz`; config present on all three |
| 13 | Hard power-off of the VIP holder, `/readyz` check, on 1.36.4 | Verified | outage about 9 to 10 s; node rejoined, VIP back by preemption, etcd synced |
| 14 | `kubectl` from WSL through the VIP | Verified | `kubectl get nodes` works with `--server https://192.168.50.10:8443` |
 
## 2. Measured numbers
 
| Measurement | Value | Notes |
|---|---|---|
| Fresh build | 20 min 48 s | run 5, tmux, downloads included |
| Reset | about 5 min | keeps HAProxy and keepalived |
| Rolling upgrade, 3 control-plane nodes | 53 min 20 s | one minor version, per-node confirm enabled |
| Hard failover, TCP check (`inter 3s fall 3`) | about 14 to 18 s | one run, probes about 2 to 3 s apart |
| Hard failover, `/readyz` check (`inter 2s fall 2`) | about 9 to 10 s | one run, plus or minus 2 s |
| API errors during upgrade, TCP check | 106 to 151 s per node | ended when HAProxy marked the node DOWN |
 
All failover numbers come from a single run each. Repeat them before quoting them as a rule.
 
## 3. Findings
 
1. **TCP load balancer check is not enough for kube-apiserver.** The port opens before the apiserver is ready, so HAProxy keeps routing to a node that cannot serve. An HTTPS `/readyz` check with `on-marked-down shutdown-sessions` fixed the detection part (README Section 3).
2. **Re-running `cluster.yml` after a failure past `kubeadm init` does not heal the cluster.** Kubespray waits for nodes to be Ready, but Cilium is installed in a later play, so the wait fails. Use `reset.yml` then a clean run.
3. **`upgrade_node_confirm` must be a JSON boolean**, and its prompt is invisible when the output goes through `tee` (the log just goes silent).
4. **Consistent checkpoints** need all three VMs powered off once etcd holds data; restore all three or none.
5. **Kubespray v2.32.0 tops out at Kubernetes 1.36.4.** A newer patch release needs a newer Kubespray tag, and Kubespray's own notes say to move one tag at a time.
6. **A running cluster does not depend on the Kubespray directory.** Kubespray is needed only to change the cluster.
## 4. Not yet run
 
1. etcd restore drill (scratch directory, not the live cluster).
2. Two nodes down at once (quorum loss), then recovery.
3. Fresh bootstrap with the new `/readyz` health check.
4. Complete upgrade re-run from `cluster-1.35.8-ready` with the new check, to compare API disturbance with finding in test 11.
5. Kubespray tag upgrade rehearsal (old tag to `v2.32.0`, then a Kubernetes upgrade).
6. Certificate expiry check and renewal.
7. Workload resilience with a PodDisruptionBudget during drain and power-off.
8. VM creation automated with a cloud image and cloud-init.
## 5. Evidence (kept outside the repo)
 
Run logs in `~/k8s-lab/`: `cluster-run-5.log`, `reset-1.log`, `upgrade-run-2.log`, `upgrade-probe-1.log`, `failover-test-1.log`, `failover-test-2.log`. etcd snapshots in `~/k8s-lab/backups/` contain every Secret and are never committed.
 
## 6. Conclusions: PoC versus production
 
To be written by the author after the open tests above. The README Section 9 (deviations) is the raw material.
 