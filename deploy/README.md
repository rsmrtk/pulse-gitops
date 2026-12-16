# deploy: GitOps-шар Pulse

Argo CD ставить Terraform. Далі все, що працює в кластері, приходить з цієї теки через app-of-apps. Ручних `kubectl apply` нема.

## Структура

```
bootstrap/   AppProject pulse і корінь pulse-root (єдиний файл із підстановками)
apps/        Helm-чарт app-of-apps: по Application на компонент і на теку platform, ApplicationSet сервісів
values/      values для чартів третіх сторін (values/<компонент>.yaml) і для сервісів (values/services/<сервіс>.yaml)
platform/    маніфести, яким потрібні CRD операторів
charts/      pulse-service: один чарт для всіх шести сервісів
```

`platform/`: `namespaces`, `storage` (клас gp3), `karpenter`, `mesh` (mTLS STRICT, AuthorizationPolicy, PodMonitor Envoy), `secrets` (ExternalSecret), `policies` (Kyverno), `quota`, `network` (NetworkPolicy), `dashboards` (ConfigMap-и Grafana, наповнює інший агент), `kafka` (Strimzi, KRaft, 3 брокери, теми), `elastic` (Elasticsearch і Kibana). Теки `karpenter`, `secrets`, `policies`, `network` це маленькі Helm-чарти, бо їм потрібні значення середовища.

## Підстановки

Усе середовищезалежне стоїть у `bootstrap/*.yaml` як `${ТОКЕН}`. Terraform підставляє їх (envsubst або `templatefile`) і застосовує спершу `project.yaml`, потім `root.yaml`. У Git немає жодної адреси, ARN чи ID акаунта.

| Токен | Звідки |
|---|---|
| REPO_URL, TARGET_REVISION | адреса репозиторію (заглушка в `apps/values.yaml`: `https://git.example.invalid/pulse.git`) і гілка |
| REGISTRY | хост ECR, без шляху. Образ: `${REGISTRY}/pulse/<сервіс>:<тег>` |
| DOMAIN, CERTIFICATE_ARN, WAF_ACL_ARN | домен, сертифікат ACM, `waf_acl_arn` з L1/edge |
| VPC_ID, VPC_CIDR | `vpc_id`, `vpc_cidr` з L1/vpc |
| LBC_ROLE_ARN, ESO_ROLE_ARN | IRSA. Порожній рядок означає EKS Pod Identity (без анотації) |
| KARPENTER_NODE_ROLE | ім'я IAM-ролі вузлів (`pulse-*`) |
| DB_SECRET_NAME, DB_HOST | секрет RDS у Secrets Manager (JSON з username і password), endpoint RDS Proxy |
| REDIS_AUTH_SECRET_NAME, REDIS_HOST | секрет токена Redis (простий рядок), primary endpoint |
| GRAFANA_ADMIN_SECRET_NAME | секрет JSON з `admin-user` і `admin-password` |
| COSIGN_SUBJECT | regexp ідентичності workflow, що підписує образи |

Тег образу кожного сервісу лежить у `apps/values.yaml` (`services:`). CI змінює лише цей рядок.

## Хвилі синхронізації

Менше число раніше. Корінь чекає, поки Application попередньої хвилі стане Healthy.

| Хвиля | Що |
|---|---|
| -50 | namespaces (мітки Istio і Pod Security) |
| -45 | NodePool і EC2NodeClass Karpenter, StorageClass gp3 |
| -40 | оператори, що ставлять CRD: AWS LB Controller, metrics-server, istio-base, External Secrets, Kyverno, Strimzi, ECK, Argo Rollouts, KEDA |
| -35 | istio-cni, ExternalSecret-и (потрібні Grafana) |
| -30 | istiod |
| -28 | kube-prometheus-stack |
| -25 | Istio ingress gateway (у ns pulse) |
| -20 | mesh (mTLS, AuthorizationPolicy), політики Kyverno, квоти |
| -10 | NetworkPolicy, Tempo, OTel Collector, OpenCost, дашборди |
| 0 | Kafka і теми, Elasticsearch і Kibana |
| 10 | ApplicationSet `pulse-services`: по Application `svc-<сервіс>` |

Kafka-ресурси не мають health-перевірки в Argo, тож сервіси стартують раніше за готовність брокерів і кілька разів перезапустяться. Це очікувано.

## Запити ресурсів

Допущення: 3 вузли arm64 spot по 2 vCPU і 8 GiB (m6g.large). Запити з відрендерених маніфестів, sidecar Istio 10m і 64Mi на под включено. Argo CD (Terraform) і системні DaemonSet-и EKS не враховано.

| Група | CPU | Пам'ять |
|---|---|---|
| Оператори й контролери (LBC, metrics-server, Istio, ESO, Kyverno, Strimzi, ECK, Rollouts, KEDA) | 810m | 1928Mi |
| Prometheus, Alertmanager, Grafana, оператор, kube-state-metrics, node-exporter x3 | 420m | 1320Mi |
| Tempo, OTel Collector, OpenCost | 170m | 464Mi |
| Kafka: 3 брокери по 250m/1Gi, topic operator | 800m | 3264Mi |
| Elasticsearch 250m/1536Mi, Kibana 100m/768Mi | 350m | 2304Mi |
| Сервіси: gateway x2, controlplane x2, statuspage x2, sloengine, meter, writer, з sidecar | 690m | 1376Mi |
| Разом | 3240m | 10656Mi |

Канарковий под додає до 110m і 192Mi. Квота ns pulse: 3 CPU і 4Gi запитів. NodePool обмежений 12 CPU і 48Gi, тож четвертий вузол Karpenter додасть сам, якщо знадобиться. Prometheus і Elasticsearch без постійних дисків: дані відновлюються щоранку.

## Як відкочується канарка

1. Новий тег у `apps/values.yaml` дає новий ReplicaSet. Rollouts кроками 10%, 50% змінює ваги маршруту `primary` у VirtualService.
2. Починаючи з другого кроку (після 10%) працює AnalysisTemplate `<сервіс>-canary-health`. Кожні 30 с він питає Prometheus про метрики Envoy `istio_requests_total` і `istio_request_duration_milliseconds` лише для подів канарки (за хешем шаблону пода).
3. Умови: частка 5xx не вище 0.01 і p99 не вище 500 мс (значення в `canary.analysis` чарту). Дві невдалі перевірки (`failureLimit: 2`) перериває роллаут.
4. Після переривання Rollout повертає вагу 100% на stable і масштабує канарку до нуля. Argo CD не бореться з цим: ваги VirtualService в `ignoreDifferences`.
5. Роллаут лишається у стані Degraded, поки в Git не з'явиться новий тег (або старий відкотять). Ручно: `kubectl argo rollouts abort <сервіс> -n pulse`.

Обмеження: канарка без трафіку не дає помилок і проходить аналіз. Для лаби потрібне навантаження (loadtest).

## Що перевірено

`helm lint` і `helm template` для чарту з кожним файлом `values/services/*.yaml`, для apps, для чотирьох чартів platform і для всіх сторонніх чартів із pinned-версіями. `kubeconform -strict` проти схем, зібраних із CRD цих самих версій (Strimzi, Kyverno, ESO, ECK, Rollouts, KEDA, Istio, Prometheus Operator, Karpenter, Argo CD). `yq` для YAML. На живому кластері нічого не запускалось.

Не перевірено: чарти Istio 1.32.1 не вдалося отримати з Helm-репозиторію (403 у цьому середовищі), рендер зроблено з тегу 1.32.1 вихідного репозиторію Istio; сумісність версій Elasticsearch 9.4.10 з ECK 3.6.0; чарт Tempo 1.24.4 позначений deprecated; `al2023@latest` в EC2NodeClass не закріплено.

## Вимоги до інших частин

- EKS: аддон EBS CSI (клас gp3), політики мережі VPC CNI, Pod Identity або IRSA для LBC і External Secrets, Karpenter зі CRD `karpenter.sh/v1`, теги `karpenter.sh/discovery: pulse` на підмережах і групі безпеки вузлів.
- Секрети в Secrets Manager з назв вище. Сервіси читають `REDIS_PASSWORD` із секрету `pulse-redis` (його немає в контракті змінних).
- Вимкнення: спершу видалити `pulse-root` з каскадом (Ingress-и забирають ALB, ресурс Kafka забирає томи EBS), потім `terraform destroy`.
- Логи в Elasticsearch ніхто не шле: ні Filebeat, ні експортер Collector не налаштовані. Потрібен окремий крок.
