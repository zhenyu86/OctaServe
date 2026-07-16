# 参数详细说明

日常修改集中在 `config/deploy.conf`。不建议直接改 `scripts/deploy-runtime.sh`，除非你要调整部署逻辑。

## 镜像和模型

`VLLM_IMAGE`：vLLM 推理容器镜像。必须填写，例如 `my-registry/vllm:hygon`。

`HOST_MODEL_PATH`：宿主机上的模型目录。脚本启动前会检查目录是否存在，并以只读方式挂载到容器。

`CONTAINER_MODEL_PATH`：模型在容器内的路径，默认 `/home/workspace`。

`SERVED_MODEL_NAME`：对外暴露的模型名，也就是 OpenAI 兼容接口里的 `model` 字段。

## 容器名称

`BACKEND_CONTAINER`：vLLM 容器名称，默认 `vllm_tp8`。

## GPU 和端口

`GPU_LIST`：vLLM 容器可见的 GPU/DCU 编号，默认 `0,1,2,3,4,5,6,7`。

`TENSOR_PARALLEL_SIZE`：vLLM 张量并行大小。8 卡部署一个模型时通常填 `8`。

`REQUIRE_TP_MATCH_GPU_COUNT`：为 `true` 时，脚本要求 `TENSOR_PARALLEL_SIZE` 等于 `GPU_LIST` 里的设备数量，避免启动后才发现并行配置错误。

`BACKEND_PORT`：vLLM 监听端口，默认 `8000`。对外访问地址是：

```text
http://服务器IP:BACKEND_PORT
```

如果同机仍有 `02_dual_instance` 在运行，默认端口 `8000` 会冲突。要么先停旧项目，要么修改 `BACKEND_PORT`。

## 挂载目录

`ENABLE_WORKSPACE_MOUNT`：是否额外挂载一个工作目录到 vLLM 容器，默认 `false`。

`HOST_WORKSPACE_PATH`：宿主机工作目录。只有 `ENABLE_WORKSPACE_MOUNT="true"` 时才需要填写。

`CONTAINER_WORKSPACE_PATH`：工作目录在容器内的路径。

`ENABLE_HYHAL_MOUNT`：是否挂载海光运行库目录，默认 `true`。

`HOST_HYHAL_PATH`：宿主机海光运行库目录，默认 `/opt/hyhal`。

`CONTAINER_HYHAL_PATH`：容器内海光运行库目录，默认 `/opt/hyhal`。

`EXTRA_MOUNTS`：额外挂载列表，格式是 `"/host/path:/container/path:ro"` 或 `"/host/path:/container/path"`。

## 日志和状态目录

`LOG_ROOT`：日志目录，默认 `runtime/logs`。

`STATE_ROOT`：运行状态目录，用来保存 supervisor PID，默认 `runtime/state`。

`LOG_TAIL_LINES`：执行 `./deploy.sh logs` 时先显示最近多少行，然后继续追踪新日志。

主要日志文件：

```text
runtime/logs/vllm.log
runtime/logs/supervisor.log
```

## 健康检查和异常恢复

`HEALTH_PATH`：健康检查路径，默认 `/health`。脚本访问 `http://127.0.0.1:BACKEND_PORT/health`。

`HEALTH_CHECK_INTERVAL_SECONDS`：supervisor 每隔多少秒检查一次。

`HEALTH_FAILURE_THRESHOLD`：连续失败多少次后触发恢复。

`STARTUP_TIMEOUT_SECONDS`：创建或恢复后端时，最多等待多久让服务变健康。

`STARTUP_POLL_INTERVAL_SECONDS`：启动等待期间，每隔多少秒检查一次健康状态。

`RESTART_COOLDOWN_SECONDS`：执行 `docker restart` 后等待多久再检查健康状态。

`RECOVERY_RECREATE_ON_RESTART_FAILURE`：如果 `docker restart` 后仍不健康，是否删除并重新创建容器。

异常恢复流程：

1. 健康检查连续失败达到阈值。
2. 先执行 `docker restart`。
3. 等待 `RESTART_COOLDOWN_SECONDS`。
4. 在 `STARTUP_TIMEOUT_SECONDS` 内等待恢复健康。
5. 如果仍失败，并且 `RECOVERY_RECREATE_ON_RESTART_FAILURE="true"`，删除容器后重新创建。

## 日志轮转和删除

`LOG_CLEANUP_INTERVAL_HOURS`：supervisor 每隔多少小时执行一次日志轮转。

`LOG_RETENTION_DAYS`：归档日志保留多少天。

`ARCHIVE_LOGS_BEFORE_CLEAR`：是否在清空当前日志前先归档压缩。

归档文件类似：

```text
vllm.log.20260714_120000.gz
supervisor.log.20260714_120000.gz
```

可以单独测试日志清理逻辑：

```bash
bash scripts/test-log-cleanup.sh
```

测试只使用 `runtime/log-cleanup-test`，不会处理真实部署日志。

## Docker 参数

`DOCKER_RESTART_POLICY`：Docker 自带重启策略，默认 `unless-stopped`。

`DOCKER_LOG_MAX_SIZE`、`DOCKER_LOG_MAX_FILES`：Docker json-file 日志限制，避免 Docker 自身日志无限增长。

`REQUIRED_DEVICE_PATHS`：启动前必须存在的设备路径。海光场景通常需要 `/dev/kfd`、`/dev/dri`、`/dev/mkfd`。

`DOCKER_EXTRA_ARGS`：传给 vLLM 容器的额外 Docker 参数，例如设备、权限、共享内存大小等。

`EXTRA_ENV_VARS`：传给 vLLM 容器的额外环境变量，格式 `KEY=value`。

脚本会自动设置：

```text
ROCR_VISIBLE_DEVICES=GPU_LIST
HIP_VISIBLE_DEVICES=0,1,2,3,4,5,6,7
CUDA_VISIBLE_DEVICES=0,1,2,3,4,5,6,7
NVIDIA_VISIBLE_DEVICES=GPU_LIST
```

其中 `HIP_VISIBLE_DEVICES` 和 `CUDA_VISIBLE_DEVICES` 使用容器内逻辑编号。

## vLLM 参数

`VLLM_COMMAND`：容器内启动 vLLM 的命令，默认 `vllm serve`。

`VLLM_ARGS`：传给 `vllm serve` 的额外参数。默认包括：

```bash
"--dtype" "bfloat16"
"--max-model-len" "131072"
"--gpu-memory-utilization" "0.90"
"--max-num-seqs" "32"
"--max-num-batched-tokens" "8192"
"--enable-chunked-prefill"
```

修改这部分时保持 Bash 数组格式：每个参数和值都单独用引号包起来。

## 常用命令

```bash
./deploy.sh validate  # 校验配置
./deploy.sh start     # 启动部署
./deploy.sh status    # 查看容器、健康状态和 supervisor 状态
./deploy.sh smoke     # 检查 /health 和 /v1/models
./deploy.sh logs      # 跟踪日志
./deploy.sh cleanup   # 手动日志轮转和清理
./deploy.sh restart   # 重启部署
./deploy.sh stop      # 停止并删除部署容器
```
