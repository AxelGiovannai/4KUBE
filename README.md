# Fleetman sur Kubernetes

Déploiement sur Kubernetes d'une application de suivi en temps réel d'une flotte de véhicules.

```
simulator → queue → tracker → mongodb
                       ↑
navigateur → webapp → api-gateway
```

## Composants

| Composant | Image | Service | Port |
|---|---|---|---|
| queue (ActiveMQ) | `supinfo4kube/queue:1.1.0` | ClusterIP | 61616 |
| position-simulator | `supinfo4kube/position-simulator:1.1.0` | aucun | — |
| position-tracker | `supinfo4kube/position-tracker:1.1.0` | ClusterIP | 8080 |
| api-gateway | `supinfo4kube/api-gateway:1.1.0` | ClusterIP | 8080 |
| webapp (nginx) | `supinfo4kube/web-app:1.1.0` | NodePort | 80 → **30080** |
| mongodb | `mongo:3.6.23` | ClusterIP | 27017 |

Seule la webapp est exposée à l'extérieur. Son nginx relaie `/api/` vers l'api-gateway à l'intérieur du cluster.

## Prérequis

- Un cluster Kubernetes et `kubectl` configuré.
- Une **StorageClass par défaut**, pour le volume de MongoDB. Sur un cluster kubeadm, par exemple :
  ```bash
  kubectl apply -f https://raw.githubusercontent.com/rancher/local-path-provisioner/v0.0.37/deploy/local-path-storage.yaml
  kubectl patch storageclass local-path -p '{"metadata":{"annotations":{"storageclass.kubernetes.io/is-default-class":"true"}}}'
  ```

## Testé sur

| | Version |
|---|---|
| Kubernetes (kubeadm) | v1.37.2 |
| kubectl | v1.37.2 |
| Runtime | containerd 2.4.2 |
| CNI | Flannel v0.28.11 |
| Stockage | local-path-provisioner v0.0.37 |

## Déploiement

```bash
kubectl apply -R -f k8s/
kubectl get pods,svc,pvc
```

Application : **http://<IP-d-un-nœud>:30080**

## Console ActiveMQ

La console n'a **pas de Service** : aucun port d'administration n'est ouvert sur le réseau (moindre privilège).
Elle n'écoute d'ailleurs que sur `127.0.0.1` dans le conteneur, donc un Service ne pourrait pas la joindre.

On y accède par un tunnel `kubectl`, réservé aux personnes qui ont accès au cluster :

```bash
kubectl port-forward deploy/fleetman-queue-deployment 8161:8161
```

1. Laisser la commande tourner dans un terminal.
2. Ouvrir **http://localhost:8161/admin** (`admin` / `admin`).
3. Onglet **Queues** → `positionQueue` : les messages reçus et consommés doivent augmenter ensemble.
4. `Ctrl+C` pour fermer le tunnel.

## Suppression

```bash
kubectl delete -R -f k8s/
```

Cette commande supprime aussi le PVC, donc les données de MongoDB.

## Notes

- **Images en 1.1.0** : les tags de l'énoncé (`1.0.1`, `web-app:1.0.0`) n'existent qu'en arm64.
- **Namespace `default` obligatoire** : les images utilisent des noms DNS complets, comme `fleetman-queue.default.svc.cluster.local`.
- **MongoDB** : 1 seule replica, stratégie `Recreate` pour ne jamais avoir deux instances sur le même volume.
- **Si les positions ne s'affichent pas** : `kubectl rollout restart deploy/fleetman-queue-deployment`.
