# Cluster kubeadm : 1 master + 2 workers

Chaque commande indique où la lancer : 💻 **PC** (hôte) ou 🖥️ **master** / **worker**.

## 1. Environnement

**Hôte :** Arch Linux, KDE Plasma, KVM + QEMU 11.1.4 + libvirt 12.10.0.

| VM | IP | MAC | vCPU | RAM | Disque |
|---|---|---|---|---|---|
| k8s-master | 192.168.122.10 | 52:54:00:00:00:10 | 2 | 4 Gio | 20 Gio |
| k8s-worker1 | 192.168.122.11 | 52:54:00:00:00:11 | 2 | 4 Gio | 20 Gio |
| k8s-worker2 | 192.168.122.12 | 52:54:00:00:00:12 | 2 | 4 Gio | 20 Gio |

**Sur les VMs :** Ubuntu 24.04 LTS, Kubernetes v1.37.4, containerd 2.2.1, Flannel v0.28.11, local-path-provisioner v0.0.37.

## 2. Préparer l'hôte 💻

```bash
sudo pacman -S qemu-full libvirt virt-install virt-manager dnsmasq openssl gettext
sudo usermod -aG libvirt $USER        # puis se reconnecter
sudo systemctl enable --now libvirtd
virsh -c qemu:///system net-start default
virsh -c qemu:///system net-autostart default
```

Le réseau `default` est un NAT `192.168.122.0/24`, avec la passerelle et le DNS en `.1`.

## 3. Image de base 💻

```bash
cd /var/lib/libvirt/images
sudo curl -fLO https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img
sudo curl -fLO https://cloud-images.ubuntu.com/noble/current/SHA256SUMS
sudo curl -fLO https://cloud-images.ubuntu.com/noble/current/SHA256SUMS.gpg
gpg --keyserver keyserver.ubuntu.com --recv-keys D2EB44626FDDC30B513D5BB71A5D6C4C7DB87C81
gpg --verify SHA256SUMS.gpg SHA256SUMS
sha256sum -c SHA256SUMS --ignore-missing
sudo chmod 444 noble-server-cloudimg-amd64.img    # l'image de base ne doit jamais changer
```

## 4. Disques et IP fixes 💻

Chaque VM a un disque *overlay* de 20 Gio, qui ne stocke que ses différences par rapport à l'image de base :

```bash
for n in master worker1 worker2; do
  sudo qemu-img create -f qcow2 -F qcow2 \
    -b /var/lib/libvirt/images/noble-server-cloudimg-amd64.img \
    /var/lib/libvirt/images/k8s-$n.qcow2 20G
done
```

Des réservations DHCP fixent les IP. Celle du master est inscrite dans les certificats du cluster, elle ne doit pas changer :

```bash
for i in 10:master 11:worker1 12:worker2; do
  virsh -c qemu:///system net-update default add ip-dhcp-host \
    "<host mac='52:54:00:00:00:${i%%:*}' name='k8s-${i##*:}' ip='192.168.122.${i%%:*}'/>" \
    --live --config
done
```

## 5. cloud-init 💻

Les fichiers sont dans `cluster/cloud-init/` :

| Fichier | Rôle | Dans git |
|---|---|---|
| `user-data.yaml.tpl` | Modèle commun aux 3 VMs | oui |
| `meta-data-<vm>.yaml` | Nom et identifiant de chaque VM | oui |
| `.env` | Secrets : hash du mot de passe, clé SSH publique | **non** |
| `user-data.yaml` | Modèle rendu, avec les secrets | **non** |

Contenu de `.env` :

```bash
K8S_PASSWD_HASH='<sortie de : openssl passwd -6>'
SSH_PUB_KEY='<contenu de ~/.ssh/id_ed25519.pub>'
```

Rendu du modèle :

```bash
cd cluster/cloud-init
set -a; source .env; set +a
envsubst '${K8S_PASSWD_HASH} ${SSH_PUB_KEY}' < user-data.yaml.tpl > user-data.yaml
```

Au premier démarrage, chaque VM :

- crée l'utilisateur `k8s` (connexion par clé SSH uniquement, mot de passe demandé pour sudo) ;
- charge `overlay` et `br_netfilter`, et active le routage (`ip_forward`, `bridge-nf-call-iptables`) ;
- installe containerd, configuré avec `SystemdCgroup = true` ;
- installe `kubelet`, `kubeadm` et `kubectl` 1.37.4 depuis `pkgs.k8s.io`, bloqués avec `apt-mark hold`.

Les images cloud n'ont pas de swap, il n'y a rien à désactiver.

## 6. Créer les VMs 💻

Depuis `cluster/cloud-init/` :

```bash
for i in 10:master 11:worker1 12:worker2; do
  virt-install --connect qemu:///system \
    --name k8s-${i##*:} --memory 4096 --vcpus 2 \
    --disk path=/var/lib/libvirt/images/k8s-${i##*:}.qcow2,format=qcow2 \
    --import --os-variant ubuntu24.04 \
    --network network=default,mac=52:54:00:00:00:${i%%:*} \
    --cloud-init user-data=$PWD/user-data.yaml,meta-data=$PWD/meta-data-${i##*:}.yaml \
    --graphics none --noautoconsole
done
```

Vérification, après 2 à 3 minutes :

```bash
virsh -c qemu:///system net-dhcp-leases default        # 3 baux : .10, .11, .12
ssh k8s@192.168.122.10 'cloud-init status --long'      # status: done, errors: []
```

## 7. Créer le cluster

🖥️ **master** :

```bash
sudo kubeadm init --apiserver-advertise-address=192.168.122.10 --pod-network-cidr=10.244.0.0/16
mkdir -p ~/.kube && sudo cp /etc/kubernetes/admin.conf ~/.kube/config && sudo chown $(id -u):$(id -g) ~/.kube/config
kubectl apply -f https://github.com/flannel-io/flannel/releases/download/v0.28.11/kube-flannel.yml
```

`10.244.0.0/16` est la plage des Pods attendue par Flannel.

🖥️ **chaque worker**, avec la commande affichée à la fin de `kubeadm init` :

```bash
sudo kubeadm join 192.168.122.10:6443 --token <token> --discovery-token-ca-cert-hash sha256:<hash>
```

Le jeton expire après 24 h. Pour en générer un nouveau, sur le master : `sudo kubeadm token create --print-join-command`.

## 8. Déployer Fleetman

🖥️ **master**, la StorageClass pour MongoDB :

```bash
kubectl apply -f https://raw.githubusercontent.com/rancher/local-path-provisioner/v0.0.37/deploy/local-path-storage.yaml
kubectl patch storageclass local-path -p '{"metadata":{"annotations":{"storageclass.kubernetes.io/is-default-class":"true"}}}'
```

💻 **PC**, depuis la racine du dépôt :

```bash
scp -r k8s k8s@192.168.122.10:
```

🖥️ **master** :

```bash
kubectl apply -R -f k8s/
kubectl get nodes,pods -o wide
```

L'application répond sur **http://192.168.122.11:30080** et **http://192.168.122.12:30080**.

## 9. Utilisation au quotidien 💻

Les VMs ne démarrent pas automatiquement :

```bash
for n in master worker1 worker2; do virsh -c qemu:///system start k8s-$n; done
for n in master worker1 worker2; do virsh -c qemu:///system shutdown k8s-$n; done
```

`kubectl` sur le PC pointe vers un autre cluster. Pour le cluster des VMs, passer par le master : `ssh k8s@192.168.122.10 kubectl …`.

## 10. Haute disponibilité

| Composant | Replicas | Probes |
|---|---|---|
| webapp | 2 | readiness + liveness `httpGet /` |
| api-gateway | 2 | startup + readiness + liveness `tcpSocket 8080` |
| position-tracker | 2 | startup + readiness + liveness `tcpSocket 8080` |
| queue | 1 | startup + readiness + liveness `tcpSocket 61616` |
| mongodb | 1 | startup + readiness + liveness `exec mongo … ping` |
| position-simulator | 1 | aucune (aucun port ouvert) |

**Pourquoi 1 seul replica pour certains composants :**

- **mongodb :** le volume local-path n'existe que sur un nœud ;
- **queue :** deux brokers ActiveMQ indépendants se partageraient les messages au hasard ;
- **simulator :** deux instances enverraient des positions en double.

**Répartition :** une `topologySpreadConstraint` place les 2 replicas sur des workers différents. Ses réglages :

- `DoNotSchedule` rend la répartition obligatoire ;
- `nodeTaintsPolicy: Honor` ignore le master et les workers en panne dans le calcul ;
- `matchLabelKeys: [pod-template-hash]` ne compte que les Pods de la même version, ce qui évite les déséquilibres pendant un rolling update.

**Limite des probes :** les images n'ont pas d'endpoint de santé (`/actuator/health` renvoie 404). Une probe `tcpSocket` vérifie seulement que le port est ouvert. Elle ne détecte pas un blocage interne.

### Test de panne

Méthode :

1. `curl` toutes les 2 s sur `http://192.168.122.12:30080` ;
2. `virsh destroy k8s-worker1` pour couper brutalement le worker.

| | Avant (1 replica, sans probes) | Après (2 replicas + probes) |
|---|---|---|
| Worker `NotReady` | ~40 s | ~40 s |
| Pods recréés sur l'autre worker | ~5 min 40 s | ~5 min 40 s, sans effet visible |
| **Indisponibilité** | **~6 min en continu** | **~55 s, par intermittence** |
| `502` au redémarrage | oui | non (readiness) |

Ce qu'on observe :

- **Les ~55 s restantes :** tant que le nœud n'est pas déclaré `NotReady`, le Service envoie encore une partie des requêtes vers les Pods morts.
- **La queue :** elle n'a qu'un replica. Pendant ~5 min, l'API répond, mais les positions ne bougent plus.
- **Quand le worker revient :** les Pods ne se redistribuent pas seuls. Il faut lancer, sur le master :
  ```bash
  kubectl rollout restart deployment fleetman-webapp-deployment fleetman-api-gateway-deployment fleetman-position-tracker-deployment
  ```

**Pistes d'amélioration :**

- réduire `tolerationSeconds` pour la queue : recréation en ~30 s au lieu de 5 min ;
- ajouter `preStop: sleep 5` sur les applis Spring, pour éviter un `502` pendant les mises à jour ;
- ajouter Spring Boot Actuator, pour de vrais health checks ;
- ajouter un index ou un TTL sur les positions MongoDB.

## 11. Choix techniques

| Choix | Raison |
|---|---|
| VMs KVM plutôt que kind ou Minikube | Vrais nœuds, chacun avec son noyau, son réseau et son kubelet |
| Ubuntu 24.04 LTS | LTS la plus éprouvée avec kubeadm |
| Image cloud + cloud-init | VMs reproductibles, sans installation manuelle |
| Mot de passe sudo en plus de la clé SSH | Une clé volée ne suffit pas pour devenir root |
| Secrets hors de git | Un hash de mot de passe peut être cassé hors ligne |
| `SystemdCgroup = true` | containerd et kubelet utilisent le même gestionnaire de cgroups |
| `apt-mark hold` | Les mises à jour de Kubernetes se font volontairement, avec `kubeadm upgrade` |
| local-path-provisioner | Stockage simple. Limite : les données restent sur un seul nœud |
| Pas de Service pour la console ActiveMQ | Moindre privilège : accès par `kubectl port-forward` uniquement |

## 12. Problèmes rencontrés

| Problème | Cause | Solution |
|---|---|---|
| `qemu-guest-agent` absent après le premier démarrage | DNS de l'hôte indisponible à ce moment-là | Installer le paquet à la main ou recréer la VM |
| `sudo: a terminal is required` via `ssh` | sudo demande un mot de passe | `ssh -t` |
| `REMOTE HOST IDENTIFICATION HAS CHANGED` | VM recréée, donc nouvelles clés d'hôte | `ssh-keygen -R <ip>` |
| Images en `exec format error` | Les tags 1.0.x n'existent qu'en arm64 | Utiliser les tags 1.1.0 |
| `/api/vehicles/` ne répond plus après un redémarrage de la queue | Le tracker garde une connexion ActiveMQ morte | `kubectl rollout restart deployment fleetman-position-tracker-deployment` |
| `/api/vehicles/` de plus en plus lent | MongoDB accumule les positions, sans index | Vider la collection, ou ajouter un index |
| Les 2 replicas sur le même worker | Contrainte en `ScheduleAnyway`, et anciens Pods comptés pendant le rollout | `DoNotSchedule` + `matchLabelKeys` |
