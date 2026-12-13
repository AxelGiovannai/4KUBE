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

> `dnsmasq` fournit le DHCP et le DNS du réseau des VMs. `openssl` sert à générer le hash du mot de passe, et `gettext` fournit `envsubst`.

### Étape 2.2 : autoriser son utilisateur à gérer les VMs

```bash
sudo usermod -aG libvirt $USER
```

> Il faut se déconnecter puis se reconnecter pour que le groupe soit pris en compte.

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

> **Attention :** il faut bien prendre le fichier `.img`. Le fichier `-lxd.tar.xz`, au nom proche, est destiné aux conteneurs LXD, pas aux VMs.

### Étape 3.2 : vérifier l'authenticité et l'intégrité

```bash
gpg --keyserver keyserver.ubuntu.com --recv-keys D2EB44626FDDC30B513D5BB71A5D6C4C7DB87C81
gpg --verify SHA256SUMS.gpg SHA256SUMS
sha256sum -c SHA256SUMS --ignore-missing
```

> **Résultat attendu :** `Bonne signature de « UEC Image Automatic Signing Key »` (`Good signature` en anglais), puis `resolute-server-cloudimg-amd64.img: OK`.
>
> L'avertissement `This key is not certified with a trusted signature` est normal : il dit seulement que la clé n'a pas été signée par une clé de confiance de son propre trousseau.
>
> La signature GPG prouve que la liste des empreintes vient bien de Canonical. L'empreinte SHA256 prouve que l'image téléchargée n'a pas été modifiée.

### Étape 3.3 : protéger l'image en écriture

```bash
sudo chmod 444 resolute-server-cloudimg-amd64.img
```

> Les disques des 3 VMs s'appuient sur ce fichier. S'il était modifié, les 3 VMs seraient corrompues.

## 4. Disques et IP fixes (hôte)

### Étape 4.1 : créer un disque par VM

```bash
for n in master worker1 worker2; do
  sudo qemu-img create -f qcow2 -F qcow2 \
    -b /var/lib/libvirt/images/resolute-server-cloudimg-amd64.img \
    /var/lib/libvirt/images/k8s-$n.qcow2 20G
done
```

> Chaque disque est un *overlay*. Il ne stocke que les différences par rapport à l'image de base, donc il ne pèse que quelques Kio au départ. Les 20 Gio sont une taille maximale, pas un espace réservé.

### Étape 4.2 : réserver une IP fixe pour chaque VM

```bash
virsh -c qemu:///system net-update default add ip-dhcp-host \
  "<host mac='52:54:00:00:00:10' name='k8s-master' ip='192.168.122.10'/>" --live --config

virsh -c qemu:///system net-update default add ip-dhcp-host \
  "<host mac='52:54:00:00:00:11' name='k8s-worker1' ip='192.168.122.11'/>" --live --config

virsh -c qemu:///system net-update default add ip-dhcp-host \
  "<host mac='52:54:00:00:00:12' name='k8s-worker2' ip='192.168.122.12'/>" --live --config
```

> Le DHCP attribue toujours la même IP à la même adresse MAC. L'IP du master ne doit jamais changer : elle est inscrite dans les certificats du cluster et dans la configuration des workers.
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

> Seulement si `~/.ssh/id_ed25519.pub` n'existe pas encore. Les VMs n'acceptent que cette clé pour la connexion SSH.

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

> **Attention :** les guillemets simples sont obligatoires. Le hash contient des `$`, que le shell interpréterait sinon comme des variables.

### Étape 5.3 : générer le `user-data.yaml`

```bash
set -a; source .env; set +a
envsubst '${K8S_PASSWD_HASH} ${SSH_PUB_KEY}' < user-data.yaml.tpl > user-data.yaml
```

> `set -a` exporte les variables lues dans `.env`, pour qu'`envsubst` puisse les voir. La liste entre guillemets limite le remplacement à ces deux variables.
>
> **Vérification :** `grep -c '\${' user-data.yaml` doit afficher `0` : plus aucune variable n'est à remplacer.

**Ce que fait le modèle au premier démarrage de chaque VM :**

- il crée l'utilisateur `k8s`, qui se connecte uniquement par clé SSH et doit taper son mot de passe pour `sudo` ;
- il installe toutes les mises à jour de l'OS (le nouveau noyau sera chargé à l'étape 6.3) ;
- il charge les modules `overlay` et `br_netfilter`, et active le routage (`ip_forward`, `bridge-nf-call-iptables`) ;
- il installe containerd, configuré avec `SystemdCgroup = true` ;
- il installe `kubelet`, `kubeadm` et `kubectl` 1.37.4 depuis `pkgs.k8s.io`, et les bloque avec `apt-mark hold`. La version est fixée pour que tous les nœuds aient la même, même s'ils sont créés à des dates différentes.

> Les images cloud n'ont pas de swap, il n'y a donc rien à désactiver pour Kubernetes.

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

> `--import` démarre directement sur le disque existant, sans installation. L'adresse MAC doit être celle réservée à l'étape 4.2, sinon la VM n'obtient pas son IP fixe.

### Étape 6.2 : vérifier que les VMs sont prêtes

Attendre 4 à 5 minutes, le temps que cloud-init installe les mises à jour et les paquets.

```bash
virsh -c qemu:///system net-dhcp-leases default
ssh k8s@192.168.122.10 'cloud-init status --long'
```

> **Résultat attendu :** 3 baux en `.10`, `.11` et `.12`, puis `status: done` et `errors: []`. Refaire le `ssh` sur `.11` et `.12`.
>
> **Si `status: error` :** consulter `/var/log/cloud-init-output.log` sur la VM. Une erreur de DNS au premier démarrage est le cas le plus fréquent (voir la section 12).

### Étape 6.3 : redémarrer les VMs pour charger le nouveau noyau

```bash
for n in master worker1 worker2; do virsh -c qemu:///system shutdown k8s-$n; done
virsh -c qemu:///system list --all
for n in master worker1 worker2; do virsh -c qemu:///system start k8s-$n; done
```

> Attendre que `list --all` affiche les 3 VMs en `shut off` avant de lancer `start`.
>
> **Pourquoi pas un redémarrage automatique par cloud-init :** pendant le premier démarrage, `virt-install` règle la VM pour qu'elle s'éteigne au lieu de redémarrer, puis retire le disque cloud-init. Un redémarrage pendant cloud-init éteint donc la VM, et au démarrage suivant cloud-init ne trouve plus sa configuration : Kubernetes n'est jamais installé.
>
> **Vérification :** `ssh k8s@192.168.122.10 uname -r` affiche le nouveau noyau. `cloud-init status` affiche maintenant `disabled` : c'est normal, son travail est fini et son disque a été retiré.

## 7. Créer le cluster

### Étape 7.1 : initialiser le control plane (master)

Se connecter au master depuis l'hôte : `ssh k8s@192.168.122.10`.

```bash
sudo kubeadm init --apiserver-advertise-address=192.168.122.10 --pod-network-cidr=10.244.0.0/16
```

> `10.244.0.0/16` est la plage d'adresses des Pods attendue par Flannel. Elle ne doit pas chevaucher le réseau des VMs (`192.168.122.0/24`).
>
> **Important :** noter la commande `kubeadm join …` affichée à la fin. Elle sert à l'étape 7.4.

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

> **Résultat attendu :** après environ 30 s, `kubectl get nodes` affiche le master en `Ready`. Sans réseau de Pods, il reste `NotReady`.

### Étape 7.4 : ajouter les workers (chaque worker)

Se connecter à chaque worker depuis l'hôte : `ssh k8s@192.168.122.11`, puis `ssh k8s@192.168.122.12`.

```bash
sudo kubeadm join 192.168.122.10:6443 --token <token> --discovery-token-ca-cert-hash sha256:<hash>
```

> **Attention :** la commande affichée par `kubeadm init` commence par `kubeadm join`, sans `sudo` : il faut l'ajouter devant. La lancer une seule fois par worker. Une deuxième fois, elle échoue avec `kubelet.conf already exists`, car le nœud est déjà dans le cluster.
>
> Le jeton expire après 24 h. Pour en générer un nouveau, sur le master : `sudo kubeadm token create --print-join-command`.
>
> **Résultat attendu :** sur le master, `kubectl get nodes` affiche les 3 nœuds en `Ready`.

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

> **Attention :** lancer la commande depuis un autre dossier copierait un autre dossier `k8s`.

### Étape 8.3 : déployer (master)

```bash
kubectl apply -R -f k8s/
kubectl get nodes,pods -o wide
```

> **Résultat attendu :** tous les Pods en `Running`, avec un exemplaire de webapp, d'api-gateway et de tracker sur chaque worker.

L'application répond sur <http://192.168.122.11:30080> et <http://192.168.122.12:30080>.

> Un NodePort est ouvert sur tous les nœuds, même sur ceux qui n'hébergent pas de Pod webapp.

## 9. Utilisation au quotidien (hôte)

### Démarrer les VMs

```bash
for n in master worker1 worker2; do virsh -c qemu:///system start k8s-$n; done
```

> Les VMs ne démarrent pas automatiquement avec l'hôte. Le cluster est de nouveau `Ready` environ 1 minute après le démarrage.

### Arrêter les VMs

```bash
for n in master worker1 worker2; do virsh -c qemu:///system shutdown k8s-$n; done
```

> `shutdown` fait un arrêt propre. `destroy` coupe la VM brutalement, comme une coupure de courant : on ne l'utilise que pour le test de panne.

### Utiliser `kubectl`

```bash
ssh k8s@192.168.122.10 kubectl get pods -o wide
```

> **Attention :** sur l'hôte, `kubectl` pointe vers un autre cluster (local). Pour le cluster des VMs, toujours passer par le master.

## 10. Haute disponibilité

| Composant | Replicas | Probes |
| --- | --- | --- |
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

**Pistes d'amélioration :**

- réduire `tolerationSeconds` pour la queue : recréation en ~30 s au lieu de 5 min ;
- ajouter `preStop: sleep 5` sur les applis Spring, pour éviter un `502` pendant les mises à jour ;
- ajouter Spring Boot Actuator, pour de vrais health checks ;
- ajouter un index ou un TTL sur les positions MongoDB.

## 11. Choix techniques

| Choix | Raison |
| --- | --- |
| VMs KVM plutôt que kind ou Minikube | Vrais nœuds, chacun avec son noyau, son réseau et son kubelet |
| Ubuntu 26.04 LTS | LTS la plus récente, supportée jusqu'en 2031 |
| Image cloud + cloud-init | VMs reproductibles, sans installation manuelle |
| Mot de passe sudo en plus de la clé SSH | Une clé volée ne suffit pas pour devenir root |
| Secrets hors de git | Un hash de mot de passe peut être cassé hors ligne |
| `SystemdCgroup = true` | containerd et kubelet utilisent le même gestionnaire de cgroups |
| `apt-mark hold` | Les mises à jour de Kubernetes se font volontairement, avec `kubeadm upgrade` |
| local-path-provisioner | Stockage simple. Limite : les données restent sur un seul nœud |
| Pas de Service pour la console ActiveMQ | Moindre privilège : accès par `kubectl port-forward` uniquement |

## 12. Problèmes rencontrés

| Problème | Cause | Solution |
| --- | --- | --- |
| `qemu-guest-agent` absent après le premier démarrage | DNS de l'hôte indisponible à ce moment-là | Installer le paquet à la main ou recréer la VM |
| `sudo: a terminal is required` via `ssh` | sudo demande un mot de passe | `ssh -t` |
| `REMOTE HOST IDENTIFICATION HAS CHANGED` | VM recréée, donc nouvelles clés d'hôte | `ssh-keygen -R <ip>` |
| Images en `exec format error` | Les tags 1.0.x n'existent qu'en arm64 | Utiliser les tags 1.1.0 |
| `/api/vehicles/` ne répond plus après un redémarrage de la queue | Le tracker garde une connexion ActiveMQ morte | `kubectl rollout restart deployment fleetman-position-tracker-deployment` |
| `/api/vehicles/` de plus en plus lent | MongoDB accumule les positions, sans index | Vider la collection, ou ajouter un index |
| VMs éteintes et Kubernetes absent après les mises à jour | Redémarrage pendant cloud-init : `virt-install` éteint la VM et retire le disque cloud-init | Pas de redémarrage dans cloud-init, redémarrage manuel à l'étape 6.3 |
| Les 2 replicas sur le même worker | Contrainte en `ScheduleAnyway`, et anciens Pods comptés pendant le rollout | `DoNotSchedule` + `matchLabelKeys` |
