# Cluster kubeadm : 1 master + 2 workers

## 1. Environnement

**Hôte :** Arch Linux, KDE Plasma, KVM + QEMU 11.1.4 + libvirt 12.10.0.

| VM | IP | MAC | vCPU | RAM | Disque |
| --- | --- | --- | --- | --- | --- |
| k8s-master | 192.168.122.10 | 52:54:00:00:00:10 | 2 | 4 Gio | 20 Gio |
| k8s-worker1 | 192.168.122.11 | 52:54:00:00:00:11 | 2 | 4 Gio | 20 Gio |
| k8s-worker2 | 192.168.122.12 | 52:54:00:00:00:12 | 2 | 4 Gio | 20 Gio |

**Sur les VMs :** Ubuntu 26.04 LTS, Kubernetes v1.37.4, containerd 2.2.2, Flannel v0.28.11, local-path-provisioner v0.0.37.

## 2. Installation des outils (hôte)

### Étape 2.1 : installer les paquets

```bash
sudo pacman -Syu qemu-full libvirt virt-install virt-manager dnsmasq openssl gettext
```

### Étape 2.2 : autoriser son utilisateur à gérer les VMs

```bash
sudo usermod -aG libvirt $USER
```

### Étape 2.3 : démarrer libvirt et son réseau

```bash
sudo systemctl enable --now libvirtd
virsh -c qemu:///system net-start default
virsh -c qemu:///system net-autostart default
```

> Le réseau `default` est un NAT en `192.168.122.0/24`. L'hôte y joue le rôle de passerelle et de DNS, sur l'adresse `192.168.122.1`.

## 3. Image de base (hôte)

### Étape 3.1 : télécharger l'image Ubuntu et ses empreintes

```bash
cd /var/lib/libvirt/images
sudo curl -fLO https://cloud-images.ubuntu.com/resolute/current/resolute-server-cloudimg-amd64.img
sudo curl -fLO https://cloud-images.ubuntu.com/resolute/current/SHA256SUMS
sudo curl -fLO https://cloud-images.ubuntu.com/resolute/current/SHA256SUMS.gpg
```

### Étape 3.2 : vérifier l'authenticité et l'intégrité

```bash
gpg --keyserver keyserver.ubuntu.com --recv-keys D2EB44626FDDC30B513D5BB71A5D6C4C7DB87C81
gpg --verify SHA256SUMS.gpg SHA256SUMS
sha256sum -c SHA256SUMS --ignore-missing
```

### Étape 3.3 : protéger l'image en écriture

```bash
sudo chmod 444 resolute-server-cloudimg-amd64.img
```

## 4. Disques et IP fixes (hôte)

### Étape 4.1 : créer un disque par VM

```bash
for n in master worker1 worker2; do
  sudo qemu-img create -f qcow2 -F qcow2 \
    -b /var/lib/libvirt/images/resolute-server-cloudimg-amd64.img \
    /var/lib/libvirt/images/k8s-$n.qcow2 20G
done
```

### Étape 4.2 : réserver une IP fixe pour chaque VM

```bash
virsh -c qemu:///system net-update default add ip-dhcp-host \
  "<host mac='52:54:00:00:00:10' name='k8s-master' ip='192.168.122.10'/>" --live --config

virsh -c qemu:///system net-update default add ip-dhcp-host \
  "<host mac='52:54:00:00:00:11' name='k8s-worker1' ip='192.168.122.11'/>" --live --config

virsh -c qemu:///system net-update default add ip-dhcp-host \
  "<host mac='52:54:00:00:00:12' name='k8s-worker2' ip='192.168.122.12'/>" --live --config
```

> Le DHCP attribue toujours la même IP à la même adresse MAC.  
> L'IP du master ne doit jamais changer : elle est inscrite dans les certificats du cluster et dans la configuration des workers.
>
> **Vérification :** `virsh -c qemu:///system net-dumpxml default` doit afficher les 3 lignes `<host …/>`.

## 5. cloud-init (hôte)

cloud-init configure chaque VM automatiquement à son premier démarrage. Les fichiers sont dans `cluster/cloud-init/` :

| Fichier | Rôle | Dans git |
| --- | --- | --- |
| `user-data.yaml.tpl` | Modèle commun aux 3 VMs | oui |
| `meta-data-<vm>.yaml` | Nom et identifiant de chaque VM | oui |
| `.env` | Secrets : hash du mot de passe, clé SSH publique | **non** |
| `user-data.yaml` | Modèle rendu, avec les secrets | **non** |

### Étape 5.1 : créer une clé SSH (si besoin)

```bash
ssh-keygen -t ed25519
```

### Étape 5.2 : créer le fichier `.env`

Depuis la racine du dépôt :

```bash
cd cluster/cloud-init
openssl passwd -6
```

Copier le hash obtenu dans `.env`, avec la clé publique SSH :

```bash
K8S_PASSWD_HASH='<hash obtenu ci-dessus>'
SSH_PUB_KEY='<contenu de ~/.ssh/id_ed25519.pub>'
```

### Étape 5.3 : générer le `user-data.yaml`

```bash
set -a; source .env; set +a
envsubst '${K8S_PASSWD_HASH} ${SSH_PUB_KEY}' < user-data.yaml.tpl > user-data.yaml
```

**Ce que fait le modèle au premier démarrage de chaque VM :**

- il crée l'utilisateur `k8s`, qui se connecte uniquement par clé SSH et doit taper son mot de passe pour `sudo` ;
- il installe toutes les mises à jour de l'OS (le nouveau noyau sera chargé à l'étape 6.3) ;
- il charge les modules `overlay` et `br_netfilter`, et active le routage (`ip_forward`, `bridge-nf-call-iptables`) ;
- il installe containerd, configuré avec `SystemdCgroup = true` ;
- il installe `kubelet`, `kubeadm` et `kubectl` 1.37.4 depuis `pkgs.k8s.io`, et les bloque avec `apt-mark hold`. La version est fixée pour que tous les nœuds aient la même, même s'ils sont créés à des dates différentes.

## 6. Créer les VMs (hôte)

### Étape 6.1 : lancer les 3 VMs

Depuis `cluster/cloud-init/` :

```bash
virt-install --connect qemu:///system \
  --name k8s-master --memory 4096 --vcpus 2 \
  --disk path=/var/lib/libvirt/images/k8s-master.qcow2,format=qcow2 \
  --import --os-variant ubuntu26.04 \
  --network network=default,mac=52:54:00:00:00:10 \
  --cloud-init user-data=$PWD/user-data.yaml,meta-data=$PWD/meta-data-master.yaml \
  --graphics none --noautoconsole

virt-install --connect qemu:///system \
  --name k8s-worker1 --memory 4096 --vcpus 2 \
  --disk path=/var/lib/libvirt/images/k8s-worker1.qcow2,format=qcow2 \
  --import --os-variant ubuntu26.04 \
  --network network=default,mac=52:54:00:00:00:11 \
  --cloud-init user-data=$PWD/user-data.yaml,meta-data=$PWD/meta-data-worker1.yaml \
  --graphics none --noautoconsole

virt-install --connect qemu:///system \
  --name k8s-worker2 --memory 4096 --vcpus 2 \
  --disk path=/var/lib/libvirt/images/k8s-worker2.qcow2,format=qcow2 \
  --import --os-variant ubuntu26.04 \
  --network network=default,mac=52:54:00:00:00:12 \
  --cloud-init user-data=$PWD/user-data.yaml,meta-data=$PWD/meta-data-worker2.yaml \
  --graphics none --noautoconsole
```

### Étape 6.2 : vérifier que les VMs sont prêtes

Attendre 4 à 5 minutes, le temps que cloud-init installe les mises à jour et les paquets.

```bash
virsh -c qemu:///system net-dhcp-leases default
ssh k8s@192.168.122.10 'cloud-init status --long'
```

### Étape 6.3 : redémarrer les VMs pour charger le nouveau noyau

```bash
for n in master worker1 worker2; do virsh -c qemu:///system shutdown k8s-$n; done
virsh -c qemu:///system list --all
for n in master worker1 worker2; do virsh -c qemu:///system start k8s-$n; done
```

> Attendre que `list --all` affiche les 3 VMs en `shut off` avant de lancer `start`.

## 7. Créer le cluster

### Étape 7.1 : initialiser le control plane (master)

Se connecter au master depuis l'hôte : `ssh k8s@192.168.122.10`.

```bash
sudo kubeadm init --apiserver-advertise-address=192.168.122.10 --pod-network-cidr=10.244.0.0/16
```

### Étape 7.2 : configurer `kubectl` (master)

```bash
mkdir -p ~/.kube
sudo cp /etc/kubernetes/admin.conf ~/.kube/config
sudo chown $(id -u):$(id -g) ~/.kube/config
```

> `admin.conf` contient les identifiants administrateur du cluster. On le copie pour pouvoir utiliser `kubectl` sans `sudo`.

### Étape 7.3 : installer le réseau des Pods (master)

```bash
kubectl apply -f https://github.com/flannel-io/flannel/releases/download/v0.28.11/kube-flannel.yml
```

> Après environ 30 s, `kubectl get nodes` affiche le master en `Ready`. Sans réseau de Pods, il reste `NotReady`.

### Étape 7.4 : ajouter les workers (chaque worker)

Se connecter à chaque worker depuis l'hôte : `ssh k8s@192.168.122.11`, puis `ssh k8s@192.168.122.12`.

```bash
sudo kubeadm join 192.168.122.10:6443 --token <token> --discovery-token-ca-cert-hash sha256:<hash>
```

## 8. Déployer Fleetman

### Étape 8.1 : installer le stockage (master)

```bash
kubectl apply -f https://raw.githubusercontent.com/rancher/local-path-provisioner/v0.0.37/deploy/local-path-storage.yaml
kubectl patch storageclass local-path -p '{"metadata":{"annotations":{"storageclass.kubernetes.io/is-default-class":"true"}}}'
```

> Kubeadm ne fournit aucune StorageClass. Sans elle, le volume de MongoDB resterait en `Pending`.

### Étape 8.2 : copier les manifests sur le master (hôte)

Depuis la racine du dépôt :

```bash
scp -r k8s k8s@192.168.122.10:
```

### Étape 8.3 : déployer (master)

```bash
kubectl apply -R -f k8s/
kubectl get nodes,pods -o wide
```

L'application répond sur <http://192.168.122.11:30080> et <http://192.168.122.12:30080>.

## 9. Utilisation au quotidien (hôte)

### Démarrer les VMs

```bash
for n in master worker1 worker2; do virsh -c qemu:///system start k8s-$n; done
```

### Arrêter les VMs

```bash
for n in master worker1 worker2; do virsh -c qemu:///system shutdown k8s-$n; done
```

### Utiliser `kubectl`

```bash
ssh k8s@192.168.122.10 kubectl get pods -o wide
```

## 10. Haute disponibilité

| Composant | Replicas | Probes |
| --- | --- | --- |
| webapp | 2 | readiness + liveness `httpGet /` |
| api-gateway | 2 | startup + readiness + liveness `tcpSocket 8080` |
| position-tracker | 2 | startup + readiness + liveness `tcpSocket 8080` |
| queue | 1 | startup + readiness + liveness `tcpSocket 61616` |
| mongodb | 1 | startup + readiness + liveness `exec mongo … ping` |
| position-simulator | 1 | aucune (aucun port ouvert) |

### Pourquoi certains composants n'ont qu'un replica

MongoDB, la queue et le simulator restent à un seul exemplaire, car en ajouter un deuxième poserait plus de problèmes que ça n'en réglerait :

- **MongoDB** stocke ses données sur un volume local-path, qui n'existe que sur un seul nœud. Un deuxième Pod ne pourrait pas y accéder depuis l'autre worker.
- **La queue** : deux brokers ActiveMQ ne partageraient rien entre eux. Chaque message n'arriverait que dans l'un des deux, au hasard.
- **Le simulator** : deux instances enverraient chacune leurs positions, et chaque véhicule apparaîtrait en double.

### Répartition des replicas

Pour que la panne d'un worker n'emporte pas les deux replicas d'un composant, on oblige Kubernetes à les placer sur deux workers différents, avec une `topologySpreadConstraint`. Trois réglages la rendent fiable :

- `whenUnsatisfiable: DoNotSchedule` rend la règle obligatoire. Avec `ScheduleAnyway`, ce n'était qu'une préférence, et les 2 replicas se retrouvaient parfois sur le même worker.
- `nodeTaintsPolicy: Honor` sort du calcul le master et les workers en panne, puisqu'aucun Pod ne peut y être placé de toute façon.
- `matchLabelKeys: [pod-template-hash]` ne compte que les Pods de la nouvelle version pendant une mise à jour. Sans lui, les anciens Pods encore présents faussaient le calcul.

### Test de panne

Méthode :

1. `curl` toutes les 2 s sur `http://192.168.122.12:30080` ;
2. `virsh destroy k8s-worker1` pour couper brutalement le worker.

| | Avant (1 replica, sans probes) | Après (2 replicas + probes) |
| --- | --- | --- |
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

## 11. Choix techniques

| Choix | Raison |
| --- | --- |
| VMs KVM plutôt que kind ou Minikube | Vrais nœuds, chacun avec son noyau, son réseau et son kubelet |
| Ubuntu 26.04 LTS | LTS la plus récente, supportée jusqu'en 2031 |
| Image cloud + cloud-init | VMs reproductibles, sans installation manuelle |
| Mot de passe sudo en plus de la clé SSH | Une clé volée ne suffit pas pour devenir root |
| `SystemdCgroup = true` | containerd et kubelet utilisent le même gestionnaire de cgroups |
| `apt-mark hold` | Les mises à jour de Kubernetes se font volontairement, avec `kubeadm upgrade` |
| local-path-provisioner | Stockage simple sur un seul nœud |

## 12. Problèmes rencontrés

| Problème | Cause | Solution |
| --- | --- | --- |
| `qemu-guest-agent` absent après le premier démarrage | DNS de l'hôte indisponible à ce moment-là | Installer le paquet à la main ou recréer la VM |
| Images en `exec format error` | Les tags 1.0.x n'existent qu'en arm64 | Utiliser les tags 1.1.0 |
| `/api/vehicles/` ne répond plus après un redémarrage de la queue | Le tracker garde une connexion ActiveMQ morte | `kubectl rollout restart deployment fleetman-position-tracker-deployment` |
| `/api/vehicles/` de plus en plus lent | MongoDB accumule les positions, sans index | Vider la collection, ou ajouter un index |
| VMs éteintes et Kubernetes absent après les mises à jour | Redémarrage pendant cloud-init : `virt-install` éteint la VM et retire le disque cloud-init | Pas de redémarrage dans cloud-init, redémarrage manuel à l'étape 6.3 |
| Les 2 replicas sur le même worker | Contrainte en `ScheduleAnyway`, et anciens Pods comptés pendant le rollout | `DoNotSchedule` + `matchLabelKeys` |
