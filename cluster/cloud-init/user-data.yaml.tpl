#cloud-config

ssh_pwauth: false

users:
  - name: k8s
    shell: /bin/bash
    lock_passwd: false
    sudo: ["ALL=(ALL) ALL"]
    hashed_passwd: "${K8S_PASSWD_HASH}"
    ssh_authorized_keys:
      - ${SSH_PUB_KEY}

write_files:
  - path: /etc/modules-load.d/k8s.conf
    permissions: '0644'
    content: |
      overlay
      br_netfilter
  - path: /etc/sysctl.d/k8s.conf
    permissions: '0644'
    content: |
      net.bridge.bridge-nf-call-iptables  = 1
      net.bridge.bridge-nf-call-ip6tables = 1
      net.ipv4.ip_forward                 = 1

package_update: true
package_upgrade: true
packages:
  - qemu-guest-agent
  - containerd
  - ca-certificates
  - curl
  - gpg

runcmd:
  - systemctl start qemu-guest-agent
  - modprobe overlay
  - modprobe br_netfilter
  - sysctl --system
  - mkdir -p /etc/containerd
  - containerd config default > /etc/containerd/config.toml
  - sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml
  - systemctl restart containerd
  - mkdir -p -m 755 /etc/apt/keyrings
  - curl -fsSL https://pkgs.k8s.io/core:/stable:/v1.37/deb/Release.key | gpg --dearmor --yes -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
  - echo 'deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/v1.37/deb/ /' > /etc/apt/sources.list.d/kubernetes.list
  - apt-get update
  - DEBIAN_FRONTEND=noninteractive apt-get install -y kubelet=1.37.4-1.1 kubeadm=1.37.4-1.1 kubectl=1.37.4-1.1
  - apt-mark hold kubelet kubeadm kubectl
