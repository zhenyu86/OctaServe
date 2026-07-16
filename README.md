# vLLM 8 卡单模型部署

这个项目用于在一台 8 卡机器上启动一个 vLLM 大模型实例。默认配置是一个模型容器使用 `0,1,2,3,4,5,6,7` 全部 8 张卡，`--tensor-parallel-size 8`，直接由 vLLM 对外提供 OpenAI 兼容接口。

## 目录

```text
.
├── deploy.sh                  # 命令入口
├── config/deploy.conf         # 主要配置文件，日常只改这里
├── scripts/deploy-runtime.sh  # 启动、监控、自恢复、日志管理实现
├── scripts/test-log-cleanup.sh# 日志清理逻辑测试
├── README.md                  # 快速使用
└── README_PARAMETERS.md       # 参数详细说明
```

## 快速使用

先编辑配置：

```bash
cd 03_8gpu_single_model
vim config/deploy.conf
```

至少确认这些值：

```bash
VLLM_IMAGE="你的-vllm-镜像"
HOST_MODEL_PATH="/path/to/model"
SERVED_MODEL_NAME="model"
GPU_LIST="0,1,2,3,4,5,6,7"
TENSOR_PARALLEL_SIZE="8"
```

启动：

```bash
chmod +x deploy.sh scripts/*.sh
./deploy.sh validate
./deploy.sh start
```

查看状态、日志和接口：

```bash
./deploy.sh status
./deploy.sh smoke
./deploy.sh logs
```

停止或重启：

```bash
./deploy.sh restart
./deploy.sh stop
```

手动日志轮转：

```bash
./deploy.sh cleanup
```

默认对外入口：

```text
http://服务器IP:8000
```

OpenAI 兼容接口示例：

```bash
curl http://127.0.0.1:8000/v1/models
curl http://127.0.0.1:8000/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -d '{"model":"Qwen3.6-27B","messages":[{"role":"user","content":"你好"}],"stream":false}'
```

## 生产部署能力

- 启动前校验镜像、模型目录、端口、设备路径、数组配置、GPU 数量和 TP 配置。
- vLLM 容器使用 Docker restart policy，Docker json 日志设置 `max-size` 和 `max-file`。
- supervisor 后台进程定期健康检查，连续失败后先 `docker restart`，仍失败则按配置删除并重建容器。
- 应用日志和 supervisor 日志统一落在 `runtime/logs`。
- 支持按周期轮转日志、压缩归档、按保留天数删除旧归档。
- 提供 `scripts/test-log-cleanup.sh` 单独验证日志轮转和过期清理逻辑。

如果 `02_dual_instance` 仍在运行，默认端口 `8000` 会冲突。上线前先停止旧项目，或者在 `config/deploy.conf` 修改 `BACKEND_PORT`。
