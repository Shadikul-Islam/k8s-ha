# Golden image: what is inside, and how to build it

Background for `lab-ha.md` and `lab-single.md` (laptop lab only; production VMs do not use this image). You need this only when the image must change (new base package, OS patch level).
Where to run: **[PS-Admin]** Windows PowerShell as administrator, **[WSL]** Ubuntu terminal, **[VM]** inside a lab VM.

## 1. What is inside the golden image (and what is not)

The idea: **one universal image**. It holds only what *every* node needs, whatever its role.
Anything that depends on the task is added later, by cloud-init or Ansible, never baked in.

### 1.1 Verified facts (seen in command output on 2026-12-02)

| Item | Value |
|---|---|
| OS | Oracle Linux Server 9.9 |
| Kernel | `6.12.0-208.112.5.4.el9uek` (UEK 8) |
| Boot | UEFI (Hyper-V Gen 2), Secure Boot **on**, template `MicrosoftUEFICertificateAuthority` |
| Disk | 25 GB virtual (dynamic VHDX, ~7.85 GB on disk): `sda1` 600 MB EFI, `sda2` 1 GB `/boot` (xfs), `sda3` LVM: `ol-root` 20.9 GB xfs, `ol-swap` 2.5 GB |
| cloud-init | 24.4-8.0.1.el9_8.1 (plus dhcp-client, geolite2 and python3 helper packages) |
| cloud-init config | `99-lab-datasource.cfg` (NoCloud only), `99-lab-network.cfg` (forces the NetworkManager renderer) |
| SELinux | **Enforcing** (Kubespray switches it to permissive when it runs) |
| Repos | `ol9_baseos_latest`, `ol9_appstream`, `ol9_UEKR8` |
| Users | `master1` (uid 1000, **password locked**, the OS-install user). Everything else is created by cloud-init. |
| SSH host keys / machine-id | **Removed on purpose.** Each clone creates its own on first boot (checked: two clones had different ones). |
| Network profile | **Removed on purpose.** cloud-init writes it from `network-config` (static IP). |
| Swap | `ol-swap` exists in the image. The earlier cluster was built from this same base and swap was not a problem (not re-checked since). |

### 1.2 Not verified yet: run the inventory once

I did not see these in any output, so I will not claim them: firewalld state, time sync (chronyd), kernel modules (`overlay`, `br_netfilter`), `ip_forward`, installed tools (`curl`, `tar`, `socat`, `conntrack`...), Hyper-V guest daemons (`hypervkvpd`; this is why the Hyper-V "IP address" column stays empty), listening ports.
One read-only command prints all of it (changes nothing):

```bash
# [WSL]  against any running lab VM
ssh -i ~/.ssh/k8s_lab ops@192.168.50.21 'sudo bash -s' < ~/k8s-kubespray/k8s-ha-cluster/infrastructure/image/inventory.sh
```

Send the output and Section 1.1 gets completed.

### 1.3 Rule: what goes into the image, what does not

| Need | Put it in | Why |
|---|---|---|
| Needed by **every** node, rarely changes (a base package, a kernel module list, an OS setting) | The image: add to `infrastructure/image/prepare.sh`, rebuild, new version (Section 2) | Every VM gets it for free |
| Needed by **some** roles or **one** experiment (Docker, a monitoring agent, a test tool) | cloud-init `runcmd`/`packages`, or an Ansible play, **on those VMs only** | Keeps the image universal; no rebuild |
| Changes often, or differs per node (hostname, IP, user, keys, passwords) | Config + the seed ISO (`config/settings.env`) | Never baked in |
| Secrets | Never in the image. Only in `config/settings.local.env` (git-ignored) | The image file is copied around |

When you need something new: tell me the task, and I will say which row it falls in and where to put it.

### 1.4 What is still to do after a VM is created

At the OS level: **nothing.** After the VM answers ping, cloud-init has already set the hostname, the static IP, the user with passwordless sudo, the SSH key and the SSH hardening. Role-specific work happens in the cluster stage:

| Role | Extra steps (cluster stage, lab-ha.md step 3) |
|---|---|
| master, HA topology | HAProxy + keepalived on the masters (`lb.yml`), then Kubespray |
| master, single topology | none besides Kubespray |
| worker | none besides Kubespray |

## 2. Build the golden image from scratch

You do this rarely: only when the image must change (new base package, new OS patch level).
Today's image `ol9-9-k8s-golden-20261202-v2.vhdx` came from this exact recipe.

**Starting point:** the hand-installed Oracle Linux 9.9 VM `master1`, checkpoint `clean-os` (made 2026-11-29). It was exported once; the export is kept in `%USERPROFILE%\Documents\HyperV\k8s-ha-cluster\base-vm-export` (`Export-VMCheckpoint`); the original VM and its disks were deleted on 2026-12-03, so **this export is the only copy of the base**. If that export is ever lost, the base has to be installed again by hand from the OL 9.9 ISO. Nothing in the repo can recreate it.

**1. [PS-Admin]** Import a throwaway build VM from the export (the build VM uses IP `192.168.50.11`: no other VM with that IP may be running):

```powershell
$lab = "$env:USERPROFILE\Documents\HyperV\k8s-ha-cluster"
New-Item -ItemType Directory -Path "$lab\image-build" -Force | Out-Null
$vm = Import-VM -Path "$lab\base-vm-export\master1\Virtual Machines\E3A38781-4CC9-4032-AD70-2C55BC50565A.vmcx" -Copy -GenerateNewId -VirtualMachinePath "$lab\image-build" -VhdDestinationPath "$lab\image-build\vhd"
Rename-VM $vm -NewName golden-build
Remove-VMSavedState -VMName golden-build
Start-VM golden-build
```

Why: `-Copy -GenerateNewId` leaves the export untouched. `Remove-VMSavedState` is needed because the checkpoint was taken while the VM ran (it carries a RAM state; booting from it would resume old memory instead of a fresh boot).

**2. [WSL]** Copy the two scripts in and run them (the VM has the old static IP `.11` and the user `master1`; it asks for the `master1` password):

```bash
scp ~/k8s-kubespray/k8s-ha-cluster/infrastructure/image/prepare.sh ~/k8s-kubespray/k8s-ha-cluster/infrastructure/image/seal.sh master1@192.168.50.11:/tmp/
ssh -t master1@192.168.50.11 'sudo bash /tmp/prepare.sh && sudo bash /tmp/seal.sh --yes-seal-this-vm'
```

`prepare.sh` installs cloud-init and writes the two config files. `seal.sh` removes the identity (host keys, machine-id, network profile, history), locks the build user and powers the VM off. The `&&` means a failed prepare never reaches the seal.
**Do not start `golden-build` again after sealing:** that would use up cloud-init's "first boot" and the VM would have no network.

**3. [PS-Admin]** Copy the disk, shrink it, make the checksum, protect it:

```powershell
Get-VM golden-build | Select-Object Name, State          # must be Off
$vhd = (Get-VMHardDiskDrive -VMName golden-build).Path
$lab = "$env:USERPROFILE\Documents\HyperV\k8s-ha-cluster"
$img = "$lab\golden-image\ol9-9-k8s-golden-YYYYMMDD-vN.vhdx"   # pick a new name
Copy-Item $vhd $img
Optimize-VHD -Path $img -Mode Quick
(Get-FileHash $img -Algorithm SHA256).Hash
Set-ItemProperty $img -Name IsReadOnly -Value $true
```

`Quick` mode only returns blocks that `fstrim` marked free (a Linux filesystem cannot be scanned from Windows). The saving was small: 9.19 -> 7.85 GB.

**4. [WSL]** Record the new image in the repo and in the config:

```bash
# put the new hash in infrastructure/image/image.sha256, and edit config/settings.env:
#   LAB_IMAGE_PATH=...   LAB_IMAGE_SHA256=...
cd ~/k8s-kubespray/k8s-ha-cluster && git diff
```

**5. [PS-Admin]** Delete the build VM (the image copy stays):

```powershell
Remove-VM golden-build -Force
Remove-Item "$env:USERPROFILE\Documents\HyperV\k8s-ha-cluster\image-build" -Recurse -Force
```

Then create two VMs from the new image and check them (lab-ha.md step 2, then troubleshooting.md Section 1) **before** deleting the old image.
