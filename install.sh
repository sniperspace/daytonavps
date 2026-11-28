#!/usr/bin/env bash
set -euo pipefail

# --- Helper for root/sudo ---
SUDO=""
if [ "$(id -u)" -ne 0 ]; then
    SUDO="sudo"
fi

echo "========================================="
echo "       Custom Ubuntu VM Launcher         "
echo "========================================="

# --- 1. Interactive Configuration ---
echo "Select Ubuntu Version:"
echo "  1) Ubuntu 24.04 LTS (Noble Numbat) - Recommended"
echo "  2) Ubuntu 26.04 LTS (Resolute Raccoon)"
read -rp "Choice [1]: " UBUNTU_CHOICE
UBUNTU_CHOICE=${UBUNTU_CHOICE:-1}

if [ "$UBUNTU_CHOICE" = "2" ]; then
    IMG_URL="https://cloud-images.ubuntu.com/releases/26.04/release/ubuntu-26.04-server-cloudimg-amd64.img"
    IMG_NAME="ubuntu-26.04.img"
else
    IMG_URL="https://cloud-images.ubuntu.com/releases/24.04/release/ubuntu-24.04-server-cloudimg-amd64.img"
    IMG_NAME="ubuntu-24.04.img"
fi

read -rp "VM Directory / Hostname [my-vps]: " VM_NAME
VM_NAME=${VM_NAME:-my-vps}

read -rp "RAM in MB [4096]: " RAM_MB
RAM_MB=${RAM_MB:-4096}

read -rp "CPU Cores [2]: " CPU_CORES
CPU_CORES=${CPU_CORES:-2}

read -rp "Disk Size (e.g. 20G, 40G) [20G]: " DISK_SIZE
DISK_SIZE=${DISK_SIZE:-20G}

read -rp "Host SSH Forward Port [2222]: " SSH_PORT
SSH_PORT=${SSH_PORT:-2222}

while true; do
    read -rsp "Set Root Password: " ROOT_PASS
    echo ""
    if [ -n "$ROOT_PASS" ]; then
        break
    fi
    echo "Password cannot be empty."
done

# --- 2. Install Dependencies (Debian/Ubuntu host) ---
echo "[*] Checking dependencies..."
if ! command -v qemu-system-x86_64 >/dev/null 2>&1 || ! command -v cloud-localds >/dev/null 2>&1; then
    echo "[*] Installing QEMU and cloud-image-utils..."
    $SUDO apt-get update -qq
    $SUDO apt-get install -y -qq qemu-system-x86 qemu-utils cloud-image-utils curl
fi

# --- 3. Setup Workspace & Download Image ---
mkdir -p "$VM_NAME"
cd "$VM_NAME"

if [ ! -f "$IMG_NAME" ]; then
    echo "[*] Downloading official Ubuntu cloud image..."
    curl -L --progress-bar "$IMG_URL" -o "$IMG_NAME"
fi

echo "[*] Creating and resizing VM disk to $DISK_SIZE..."
cp "$IMG_NAME" disk.qcow2
qemu-img resize disk.qcow2 "$DISK_SIZE"

# --- 4. Generate Cloud-Init Configuration ---
echo "[*] Generating cloud-init seed ISO..."
cat > user-data <<EOF
#cloud-config
hostname: ${VM_NAME}
disable_root: false
ssh_pwauth: true
chpasswd:
  expire: false
  users:
    - name: root
      password: "${ROOT_PASS}"
      type: text
packages:
  - curl
  - wget
  - git
  - htop
runcmd:
  - sed -i 's/^#*PermitRootLogin.*/PermitRootLogin yes/' /etc/ssh/sshd_config
  - sed -i 's/^#*PasswordAuthentication.*/PasswordAuthentication yes/' /etc/ssh/sshd_config
  - rm -f /etc/ssh/sshd_config.d/60-cloudimg-settings.conf
  - systemctl restart ssh || systemctl restart sshd
EOF

cat > meta-data <<EOF
instance-id: ${VM_NAME}-01
local-hostname: ${VM_NAME}
EOF

cloud-localds seed.iso user-data meta-data
# Remove plaintext password file after embedding in ISO
rm -f user-data meta-data

# --- 5. Detect KVM Support ---
if [ -e /dev/kvm ] && [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
    echo "[+] KVM acceleration detected! Enabling hardware virtualization."
    ACCEL_FLAGS="-enable-kvm -cpu host"
else
    echo "[!] /dev/kvm not available. Falling back to software emulation (slower)."
    ACCEL_FLAGS="-cpu max"
fi

# --- 6. Create Reusable Start Script ---
cat > start.sh <<EOF
#!/usr/bin/env bash
cd "\$(dirname "\$0")"
echo "Booting ${VM_NAME} (SSH forwarded to localhost:${SSH_PORT})..."
echo "Tip: Press 'Ctrl+A' then 'X' to force-stop the VM."
qemu-system-x86_64 \\
  ${ACCEL_FLAGS} \\
  -m ${RAM_MB} \\
  -smp ${CPU_CORES} \\
  -drive file=disk.qcow2,format=qcow2,if=virtio \\
  -drive file=seed.iso,format=raw,if=virtio \\
  -netdev user,id=net0,hostfwd=tcp::${SSH_PORT}-:22 \\
  -device virtio-net-pci,netdev=net0 \\
  -nographic
EOF

chmod +x start.sh

# --- 7. Launch VM ---
echo "[+] Setup complete! Starting VM..."
./start.sh
