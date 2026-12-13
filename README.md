# Fleetman sur Kubernetes

Suivi en temps réel d'une flotte de véhicules, déployé sur un cluster Kubernetes.

```text
simulator → queue → tracker → mongodb
                       ↑
navigateur → webapp → api-gateway
```

## Contenu du dépôt

| Chemin | Contenu |
| --- | --- |
| `k8s/` | Manifests, un dossier par composant |
| `cluster/cloud-init/` | Configuration des VMs du cluster |
| `docs/cluster-setup.md` | Construction du cluster (1 master + 2 workers), haute disponibilité et test de panne |

## Composants

| Composant | Image | Replicas | Service |
| --- | --- | --- | --- |
| webapp (nginx) | `supinfo4kube/web-app:1.1.0` | 2 | NodePort **30080** |
| api-gateway | `supinfo4kube/api-gateway:1.1.0` | 2 | ClusterIP 8080 |
| position-tracker | `supinfo4kube/position-tracker:1.1.0` | 2 | ClusterIP 8080 |
| queue (ActiveMQ) | `supinfo4kube/queue:1.1.0` | 1 | ClusterIP 61616 |
| position-simulator | `supinfo4kube/position-simulator:1.1.0` | 1 | aucun |
| mongodb | `mongo:3.6.23` | 1 | ClusterIP 27017 + volume 5 Gio |

- Les applis Spring (simulator, tracker, api-gateway) tournent avec le profil `production-microservice` (`SPRING_PROFILES_ACTIVE`).
- Seule la webapp est exposée. Son nginx relaie `/api/` vers l'api-gateway.
- Les composants à 2 replicas sont répartis sur les deux workers.
- Tous les composants qui écoutent sur un port ont des probes.

## Prérequis

- Un cluster Kubernetes. Celui utilisé ici est décrit dans [docs/cluster-setup.md](docs/cluster-setup.md).
- Une StorageClass par défaut, pour MongoDB. Exemple avec local-path :

  ```bash
  kubectl apply -f https://raw.githubusercontent.com/rancher/local-path-provisioner/v0.0.37/deploy/local-path-storage.yaml
  kubectl patch storageclass local-path -p '{"metadata":{"annotations":{"storageclass.kubernetes.io/is-default-class":"true"}}}'
  ```

## Déploiement

```bash
kubectl apply -R -f k8s/
kubectl get pods,svc,pvc -o wide
```

L'application est sur `http://<IP d'un nœud>:30080`, par exemple <http://192.168.122.11:30080>.

Pour tout supprimer, **y compris les données MongoDB** :

```bash
kubectl delete -R -f k8s/
```

## Console ActiveMQ

Elle n'est pas exposée (moindre privilège). Pour y accéder par un tunnel :

```bash
kubectl port-forward deploy/fleetman-queue-deployment 8161:8161
```

Ensuite :

1. Ouvrir <http://localhost:8161/admin> (`admin` / `admin`).
2. Aller dans **Queues** → `positionQueue`.

## Testé sur

| | Cluster 3 nœuds (VMs KVM) | Cluster local 1 nœud |
| --- | --- | --- |
| OS | Ubuntu 26.04 LTS | Arch Linux |
| Kubernetes | v1.37.4 | v1.37.2 |
| containerd | 2.2.2 | 2.4.2 |
| CNI / stockage | Flannel v0.28.11, local-path v0.0.37 | idem |
