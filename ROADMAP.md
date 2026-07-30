# Agent 运维排查实验平台 — Roadmap

> **项目目标**：搭建一套贴近国际化公司生产架构的实验环境，通过可控的故障注入 + Agent 自主排查 + 量化评估，系统性掌握运维 Agent（RCA Agent）的工程实践能力。
>
> **技能定位**：harness engineering（工具集成 / prompt chaining / context 管理 / 评估框架）× 后端工程功底（权限、网关、中间件）

---

## 仓库结构（3 个仓库）

| 仓库 | 类型 | 职责 | 文档 | 地址 |
|---|---|---|---|---|
| `spring-petclinic-microservices` | Fork | 业务代码 + 故障开关逻辑 | `CHANGES.md`（相对上游的改动清单） | https://github.com/Jeromefromcn/spring-petclinic-microservices |
| `lab-environment` | 新建 | compose 编排 + 场景配置 + 脚本 + 评估 | **本 ROADMAP（项目总入口）** + README | 本仓库 |
| `ops-agent-toolkit-mcp` | 新建 | MCP 工具层 | 自己的轻量 ROADMAP（工具版本节奏）+ README | https://github.com/Jeromefromcn/ops-agent-toolkit-mcp |

**不需要 config 仓库**：Spring Cloud Config Server 需要一个 Git 仓库存配置（官方的 `spring-petclinic-microservices-config`），但我们已用 Consul KV 替代 Config Server，配置直接存 KV，无需额外仓库。

## 组件清单

### 使用官方镜像（不修改）

| 组件 | 用途 |
|---|---|
| Consul | 服务发现 + 配置中心（KV 存储） |
| PostgreSQL | 业务数据存储 |
| Redis | 缓存层，同时是独立的故障注入对象 |
| Prometheus | 指标采集 |
| Grafana | 指标可视化 |
| Loki | 日志采集 |
| Jaeger | 链路追踪 |
| Toxiproxy | 连接层故障注入（超时、断连、延迟） |
| Pumba | 容器级故障注入（网络延迟、丢包、kill） |
| Kafka（Phase 4） | 消息队列，4.x KRaft 模式，无需 Zookeeper |

### 需要 Fork 并自行构建

| 仓库 | 修改内容 |
|---|---|
| `spring-petclinic/spring-petclinic-microservices` | ① 加故障注入开关（读 Consul KV）<br>② 移除 Eureka + Config Server，替换为 Consul discovery + config<br>③ 数据库切 PostgreSQL<br>④ 新增跨服务聚合接口，加长调用链 |

### 全新自建

| 仓库/模块 | 用途 |
|---|---|
| `lab-environment` | docker-compose 编排 + 故障场景配置 + 构建脚本 |
| `ops-agent-toolkit-mcp` | MCP Server，Agent 调用的工具层 |

### 构建与部署方式

采用**构建与编排解耦**的方式（对应真实公司"应用代码仓库"与"部署仓库"分离的工程习惯）：

```bash
# 在 fork 仓库里编译 + 构建镜像 + 打 tag
./mvnw clean package -pl spring-petclinic-customers-service
docker build -t ops-lab/customers-service:dev \
  -f spring-petclinic-customers-service/Dockerfile \
  spring-petclinic-customers-service
```

```yaml
# lab-environment/docker-compose.yml —— 只认镜像 tag，不依赖源码路径
services:
  customers-service:
    image: ops-lab/customers-service:dev
```

**好处**：改代码不用碰 compose 文件；方便打不同 tag 做版本对比（`v1-baseline` / `v2-with-chaos`）；各仓库职责清晰。

### 端口暴露策略

主机 80/443 已被占用，且默认规划端口（8080/3000/16686/8500/9090）与本机其他项目（`programming-learning-platform`）冲突，因此全部在常规端口基础上 +100，且仅暴露需要浏览器访问的服务：

| 服务 | 映射 | 说明 |
|---|---|---|
| API Gateway | `180:80` | 前端入口 |
| Grafana | `3100:3000` | 监控面板 |
| Jaeger UI | `16786:16686` | 链路追踪 |
| Consul UI | `8600:8500` | 服务注册状态 + KV |
| Prometheus | `9190:9090` | 可选，查原始指标 |
| MCP Server | `8865:8765` | 供 Claude Code 连接 |
| PostgreSQL / Redis / Kafka / 各业务服务 | **不暴露** | 仅容器网络内互通 |

环境隔离与清除：docker-compose 自动创建独立 bridge 网络；`docker-compose down -v` 一键清空容器/网络/volume，配合 `init-consul-kv.sh` 重新灌入基础配置，适合"跑一次场景 → 清空 → 下一场景"的循环测试。

---

## Phase 0：环境地基（约 1 周）

**目标**：把服务跑起来，人工能查到日志/指标/链路，暂不涉及 agent。

1. Fork `spring-petclinic/spring-petclinic-microservices`
2. 改造服务发现与配置：移除 Eureka discovery-server 和 Config Server，替换成 `spring-cloud-starter-consul-discovery` + `spring-cloud-starter-consul-config`
3. 数据库切到 PostgreSQL
4. 新建 `lab-environment` 仓库，写 docker-compose，编排：Consul（`-dev` 模式）、PostgreSQL、Redis、Prometheus、Grafana、Loki、Jaeger
5. 写 `build.sh`（编译 fork 仓库 → 构建镜像 → 打 tag）和 `init-consul-kv.sh`（灌入基础配置）
6. 按上表配置端口暴露

**验收标准**：浏览器能访问前端下单/查询；Jaeger 里能看到跨服务的完整调用链（至少 2 跳）；Grafana 里有 JVM 和 HTTP 指标；Loki 里能搜到业务日志。

---

## Phase 1：故障注入 + Ground Truth（约 1 周）

**目标**：能一键开关故障场景，每个场景都有明确的"正确答案"。

1. 在 fork 的业务服务里埋故障开关（读 Consul KV 的 `chaos/<service>/<name>` 路径——特意跟 `config/` 分开，避免触发 Spring Cloud Consul Config 自带的全局配置刷新/rebind；用一个独立的轻量 watcher 直接监听这个前缀、更新内存里的标志位，不走 `@ConfigurationProperties`/`ContextRefresher`）：慢查询、抛异常、跨服务调用超时、Redis 连接失败
2. 引入 Toxiproxy 卡在 PostgreSQL/Redis 前面，做连接层故障（超时、断连、延迟）
3. 引入 Pumba 做容器级故障（网络延迟、丢包、kill 容器）
4. 写 `scenarios.yaml`，每个场景记录：触发方式、影响面、**ground_truth（真实根因）**
5. 加一条聚合接口（Customers Service 主动调 Visits Service），让调用链更长，trace 更有看头

### 故障类型覆盖设计

按这五类设计，保证排查出来的"套路"有迁移价值：

1. **资源耗尽类** — 连接池打满、内存泄漏、磁盘写满
2. **网络类** — 延迟、丢包、DNS 解析失败
3. **配置错误类** — 密码错、端口错、超时参数不合理
4. **依赖故障类** — 下游服务挂了、返回异常数据
5. **服务发现类** — 未成功注册到 Consul、注册中心缓存了已下线实例、健康检查假阳性
6. **变更引入类** — 模拟"刚发布新版本后出问题"，需要关联变更记录做分析

### scenarios.yaml 示例

```yaml
chaos_scenarios:
  - name: redis_connection_timeout
    target: visits-service
    type: dependency_failure
    symptom: "visits-service P99 latency 飙升，部分请求直接失败，按请求大小/owner 看不出明显规律"
    trigger: "consul kv put chaos/visits-service/redis-timeout true"
    reset: "consul kv put chaos/visits-service/redis-timeout false"
    ground_truth: "Redis 连接超时，耗尽连接池，导致 Visits Service 查询超时/失败"
  - name: mysql_slow_query
    target: customers-service
    type: resource_exhaustion
    symptom: "Grafana 显示 customers-service P99 延迟从平时的 ~50ms 飙升到 3s+，owner 详情页明显卡顿"
    trigger: "toxiproxy-cli toxic add postgres -t latency -a latency=3000"
    reset: "toxiproxy-cli toxic remove postgres -t latency"
    ground_truth: "数据库连接层延迟 3s，导致 customers 接口 P99 飙升"
```

**验收标准**：能用一条命令开启任一故障场景，人工按"日志→指标→链路"的顺序能排查出根因，且与 ground_truth 一致。

---

## Phase 2：MCP 工具层（约 1-2 周）

**目标**：Agent 能通过工具自主查询各系统。

1. 新建独立 repo `ops-agent-toolkit-mcp`，HTTP/SSE 模式，容器化后加入同一 docker network
2. 按模块实现 tool
3. 加 `@audited` 装饰器，记录每次调用的工具名/参数/耗时/结果摘要
4. 接到 Claude Code，跑通第一个手动触发的故障

### 仓库结构

```
ops-agent-toolkit-mcp/
├── server.py           # MCP Server 入口
├── tools/
│   ├── logs.py         # search_logs()            → Loki
│   ├── metrics.py      # query_metric()           → Prometheus
│   ├── tracing.py      # get_trace/search_traces  → Jaeger
│   ├── discovery.py    # get_service_health()     → Consul
│   ├── config.py       # get_service_config()    → Consul KV
│   └── chaos.py        # toggle_chaos_scenario() → Consul KV
└── audit.py            # 工具调用审计
```

### 工具设计原则

- **只读优先**：查询类工具自由开放，写操作（重启、回滚、改配置）一律需人工审批
- **参数化而非透传**：用 `query_metric(service, metric_name)`，不要 `run_promql(query: str)` 让模型自己拼语法
- **返回结果做摘要**：Prometheus/Jaeger 原生 JSON 又长又杂，指标只返回"均值/峰值/是否超阈值"，trace 格式化成标注耗时的树状结构
- **单一职责**：`search_logs` 只查日志，不顺手塞指标；粒度细，让 Agent 自己组合
- **全链路审计**：每次调用留痕，便于复盘 Agent 的排查路径

### 审计装饰器

```python
def audited(fn):
    @functools.wraps(fn)
    async def wrapper(*args, **kwargs):
        start = time.time()
        result = await fn(*args, **kwargs)
        audit_log.append({
            "tool": fn.__name__,
            "args": kwargs,
            "duration_ms": (time.time() - start) * 1000,
            "result_preview": str(result)[:200],
        })
        return result
    return wrapper
```

**验收标准**：丢一句"订单查询变慢了"给 agent，它能自主调用 3+ 个工具，产出带证据链的排查报告。

---

## Phase 3：评估框架（约 1 周）

**目标**：把"感觉能用"变成"有数据支撑"。

1. 写批量测试脚本：遍历 `scenarios.yaml` → 注入故障 → 触发 agent 排查 → 记录结论 → 与 ground_truth 对比 → `docker-compose down -v` 清空 → 下一个
2. 定义评估指标：
   - 根因命中率
   - 平均工具调用次数
   - 平均排查耗时
   - **幻觉率**（是否编造不存在的日志/指标内容）
3. 基于评估结果迭代：优化 tool 返回格式、调整 prompt、把反复出错的场景固化成 SOP

**验收标准**：有一张"场景 × 准确率"的表格，能说清 agent 在哪类故障上强、哪类弱、为什么。

> **这是第一个可对外讲的里程碑**：「我搭了环境、注入了故障、量化评估了 agent 排查准确率」——这个叙事已经完整。

---

## Phase 4：Kafka 与异步链路（约 1 周）

**目标**：补上异步场景，这是同步 REST 排查覆盖不到的一类。

1. 加 Kafka（4.x KRaft 模式，不需要 Zookeeper）
2. 业务改造：Visits Service 创建记录后发 `visit.created` 事件，新增或改造一个 consumer 消费
3. 新增故障场景：
   - **consumer lag 堆积** — 服务无报错，但业务侧通知延迟
   - **rebalance 风暴** — 消费者频繁进出导致消费停滞，日志层面不易看出根因
   - **毒消息（poison message）** — 单条消息反复消费失败，卡住整个 partition
   - **消息积压导致 broker 磁盘写满** — 需关联业务侧消息量突增与 broker 磁盘指标
4. MCP 新增工具：`get_consumer_lag(group)`、`get_topic_info(topic)`

**验收标准**：agent 能识别"业务无报错但通知延迟"这类只能从 lag 指标看出来的问题。

---

## Phase 5：多 Agent 编排（约 1-2 周）

**目标**：从单 agent 自由调用，升级到对标字节 SRE Agent / 阿里 RCAgent 的分层架构。

### 架构

```
                 ┌─────────────────┐
   问题现象  →   │   规划 Agent     │  拆解排查计划
                 └────────┬────────┘
                          ↓
        ┌─────────┬───────┴───────┬─────────┐
        ↓         ↓               ↓         ↓
    日志 Agent  指标 Agent    链路 Agent  配置 Agent
        └─────────┴───────┬───────┴─────────┘
                          ↓
                 ┌─────────────────┐
                 │  值班长 Agent    │  汇总收敛、证据冲突显性化
                 └────────┬────────┘
                          ↓
                 ┌─────────────────┐
                 │   报告 Agent     │  结构化报告 + 证据链
                 └─────────────────┘
```

### 要点

1. **值班长 Agent 不获取新数据、不改变状态**，只做结构化推理；遇到证据缺失或冲突时**显性输出分歧**，而不是强行合并成单一结论（防幻觉的关键设计）
2. **引入 SOP 机制**：把 Phase 3 里 agent 反复排查失败的场景，写成结构化排查手册供 agent 执行（对应字节的经验：ReAct 在 1-3 轮内表现符合预期，超出后准确率明显下降，所以需要 SOP 约束而非纯靠模型自由发挥）
3. **强化 context 管理**：多轮排查时避免重复查询、避免上下文爆炸（参考 RCAgent 案例：某些实时任务 5 分钟日志的 token 量可超 20 万）
4. **每条结论必须绑定证据**：具体的查询语句、日志片段、trace 链接

**验收标准**：对比单 agent 版本，多 agent 版本在准确率和幻觉率上有可量化的改善。

---

## 后续待做

### Kubernetes —— 优先级最高的后续补充

**为什么延后**：一开始引入会让基础设施复杂度挤占 agent 排查逻辑的打磨时间。

**后续要做什么**：
- 本地 minikube/kind 起集群，把整套服务迁上去
- 用 K8s 原生 Service + DNS **替代 Consul 的服务发现职责**（Consul 保留或退役届时按需决定）
- 配置改用 ConfigMap/Secrets
- 新增 K8s 层故障场景：Pod OOMKilled、CrashLoopBackOff、探针配置错误导致流量不进来、资源限制引发驱逐
- MCP 新增工具：`kubectl_describe(resource)`、`get_pod_logs(pod)`、`get_pod_events(pod)` —— 正好回到最初"让 agent 检查容器内部配置"的原始需求

**做的时机**：Phase 3 完成后（评估框架稳定说明主线已跑通），可与 Phase 4/5 并行推进。

**为什么重要**：几乎所有国际化中大型公司的 JD 都会提到 K8s，这是"环境层面"投入产出比最高的补充。

### 离线数据排查（Trino + Hive Metastore + MinIO）

**为什么延后**：故障排查方法论跟在线服务完全是另一套（更接近"指标归因/数据质量"这条线，而非 SRE 这条线），同时消化两套技术栈会拖慢节奏。

**后续要做什么**：单独开子环境，**不用完整 Hadoop**——Trino + Hive Metastore + MinIO 组合更轻，也更贴近国际公司现在的实际选型（传统 Hive/Hadoop 正被 Trino/Spark/云数仓取代）。练的场景：ETL 任务失败或数据质量异常 → agent 查任务日志、查 Metastore 表结构、查对象存储里数据文件是否存在。

### Vault（敏感配置管理）

**为什么延后**：引入密钥管理复杂度，对当前"配置错误排查"场景不是必需项（改 Consul KV 效果一样）。

**后续要做什么**：练"密钥轮转失败、凭证过期导致服务无法连接数据库"这类故障。金融科技公司这块要求严，届时是个加分项。

### Envoy（独立网关层）

**为什么延后**：API Gateway 已承担路由职责，暂时冗余。

**后续要做什么**：练"网关层配置错误、路由规则失效、限流误伤"。选 Envoy 而非 Nginx，因为它是 Service Mesh 生态的核心组件，学习价值更高。

---

## 明确不做的（及原因）

| 组件 | 原因 |
|---|---|
| **Nacos** | 内地生态特色，国际化公司基本不用 |
| **Zookeeper** | 正在被行业淘汰（Kafka 4.0 已彻底移除 ZK 支持，KRaft 成为唯一模式），学习价值持续走低 |
| **Dubbo** | 与 Nacos 同理，国际公司更倾向 gRPC 或 REST |
| **etcd（独立部署）** | 核心价值场景是给 K8s 做底层存储 / 自研分布式系统的协调原语，不是应用层直接调用的对象。「了解它解决什么问题」即可，无需真搭 |
| **Pinpoint / SkyWalking** | Jaeger + OpenTelemetry 已覆盖需求且更贴近国际主流（OTel 是 CNCF 里仅次于 K8s 的活跃项目）。想体验字节码注入可另找环境试玩，不占主线时间 |
| **完整 Hadoop / HDFS / YARN** | 太重，且传统大数据栈在国际化公司里正被替代 |
| **Spring Cloud Config + Git 后端** | Git clone/轮询偏重、非实时，已用 Consul KV 替代（一个组件同时解决服务发现 + 配置管理） |

---

## 技术选型的国际市场适配度评估

> 说明：以下基于行业通用认知，非某家公司确切技术栈。

### 高价值 — 任何国际化后端/基础设施岗位都会遇到

| 组件 | 说明 |
|---|---|
| **Kafka** | 金融/交易系统核心组件，行情流、订单流、事件驱动架构离不开它，**投入产出比最高** |
| **Prometheus + Grafana** | 事实上的监控标准，几乎不会被替代 |
| **Redis** | 全球通用，缓存/会话/限流场景 |
| **PostgreSQL** | 在国际化公司（尤其金融）比 MySQL 更常见 |
| **Jaeger / OpenTelemetry** | OTel 是可观测性的行业标准方向，比学任何单一厂商方案都保值 |
| **Docker Compose 基本功** | 不管公司用不用 K8s，这是地基 |

### 中等价值 — 有用，但要清楚定位

| 组件 | 说明 |
|---|---|
| **Consul** | 现在的定位更多是"没上 K8s 时的备选方案"，国际化公司主流是 K8s 原生服务发现 + etcd。学它没问题，但要明白**K8s 才是后续最该补的那块**。更重要的是内化「排查服务发现类故障」的方法论——不管底层是 Consul 还是 K8s，查注册状态、查健康检查、查网络连通性的思路是通用的 |
| **Spring Boot / Java 微服务** | Java 在企业后端（尤其金融机构中后台：风控、清结算、报表）广泛存在。但偏交易/量化的核心系统更常用 C++（低延迟）+ Python（研究/策略）。15 年 Java 背景本身是资产，同时**MCP tool 层要设计得语言无关**——查日志、查指标本质上跟服务用什么语言写的无关，这样能力可迁移 |

---

## 时间估算与里程碑

| 阶段 | 预估 | 交付物 |
|---|---|---|
| Phase 0-1 | 2 周 | 可复现的故障实验环境 |
| Phase 2-3 | 2-3 周 | **可展示的 MVP**：MCP 工具集 + 评估数据 |
| Phase 4-5 | 2-3 周 | 多 agent 架构 + 异步场景覆盖 |
| K8s 补充 | 2 周 | 云原生版本，JD 匹配度大幅提升 |

**建议**：如果时间紧，优先把 Phase 0-3 做扎实。「搭环境 + 注入故障 + 量化评估准确率」这个完整叙事，比把所有组件都堆齐但每个都浅尝辄止更有说服力。

---

## 参考案例（架构设计依据）

- **字节跳动 SRE Agent**：ReAct 在 1-3 轮交互内准确率符合预期，超出后明显下降 → 引入自定义 SOP 语言约束 agent 执行
- **阿里 RCAgent**（阿里巴巴 + 清华 + 南大）：工具增强的自治 RCA 框架，已在阿里云实际使用；暴露的关键工程挑战是超大规模日志的 context 管理
- **阿里云智能运维助手**：多智能体协同 + 故障注入评测集验证泛化性
- **ninoxAI / Nightwatch**（开源）：聚类 → 调查 → 建议三段式，严格只读设计，Docker Compose 一键部署，可直接读代码参考工具封装与 prompt 组织方式
