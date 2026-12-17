# Qwen3-Omni(gspo ASR)DSpark 训练与推理问题梳理(原因与解决办法)

> **背景**:verifier = `/mnt/nfs/models/qwen3_omni_asr_gspo`(30B-A3B MoE,thinker 文本栈 48 层 / hidden 2048 / vocab 152064);dspark draft = 5 层,block_size 7 → K=7。训练仓 `omni_dflash2/speculators`(分支 `omni_dspark_train`,基线 hsc-v0.9.0);服务栈 vllm + vllm-ascend(Ascend 910B,TP=4)。
> ★ 数量 = 重要度(★★★ = 项目级关键问题)。深度细节(张量流/代码改动清单)见《dspark_dflash2_训练全梳理.md》。

---

## 一、训练侧

### A. 数据链路

**A1 ★★★ 中文 token 被词表裁剪掉,中文接受率崩溃**
- 现象:dspark 对中文 token 接受率极低;参数审计(commit c74a6f7)发现高段 token ID 全部缺失。
- 原因:`--draft-vocab-size 32000` 的 t2d/d2t 裁剪按频次选词,只覆盖 target ID [0, 66581];Qwen tokenizer 的中文 token 集中在高段 ID,全部被裁。
- 解决:直接用**全词表 152064**,废弃裁剪链路(token_freq / check_vocab 只在裁剪时才需要)。

**A2 ★★ 词频统计被音频占位符淹没**
- 现象:token_freq 统计严重偏向占位 token,裁剪词表的中文覆盖进一步劣化。
- 原因:每条样本含 ~130 个音频占位 token,统计全部 input_ids 会挤掉内容 token。
- 解决:merge 阶段**只统计 loss_mask==1(响应)的 token**。

**A3 ★★★ chat template 静默丢角色(连带丢音频)**
- 现象:渲染结果缺音频占位,多模态隐状态抽取拿不到输入。
- 原因:Qwen3-Omni chat template 只认 user/system/assistant/tool,数据里的 human/gpt 被静默丢弃,音频占位随角色一起丢。
- 解决:convert 阶段角色归一化 human→user、gpt→assistant。

**A4 ★★ file:// URL 被 `#` 截断**
- 现象:部分样本 404,静默丢数据。
- 原因:音频绝对路径含 `#` 未转义,URL 在 fragment 处截断,server 404。
- 解决:`preprocessing.py` 对路径 `quote()`。

**A5 ★★ 空 JSONL 静默通过,深处爆 StopIteration**
- 现象:上游产出 0 字节文件,报错位置远离根因,极难排查。
- 解决:五层守卫——convert 0 行硬失败(附前 3 行跳过行诊断)、regen 0 行拒绝写文件、shell 层 `[[ -s ]]` + 陈旧标志守卫、库层 0 字节文件 ValueError(直指上游)、merge 分片行数对账。

**A6 ★★ regen 单条超时中止整批**
- 现象:数据再生偶发一条超时,`pool.map` 把整批任务中止,重跑成本大。
- 解决:改 submit + as_completed(单条失败不再中止)、每请求超时 3600s、增量落盘 + flush、失败进 `*.failed.log`、`--resume` 只补失败行。

**A7 ★ 自带 regenerate-responses 丢音频引用**
- 原因:speculators 自带命令输出 token-only 行,丢掉多模态引用,后续隐状态抽取无法进行。
- 解决:自写 regen 子命令,只重写 `conversations[-1].value`,保留音频 parts。

### B. 配置与权重

**B1 ★★★ 嵌套 config 读错**
- 现象:层数/hidden/vocab 读取失败或读错值,draft 几何种错。
- 原因:Qwen3-Omni 顶层 config 没有 `text_config`,只有 thinker/talker/code2wav;文本 LLM 藏在 `thinker_config.text_config`。
- 解决:`get_verifier_config()` 解包 + `is_qwen3_omni_verifier()` 判定;`create_transformer_layer_config()`、`launch_vllm.py` 层数校验同步解包。

**B2 ★★★ talker/code2wav 权重污染**
- 现象(潜伏):Omni checkpoint 三塔同图,权重初始化时**静默**把语音合成塔(talker)的 embedding/lm_head 装进文本 draft,不报错但训练废掉。
- 原因:原版"最短后缀匹配胜出",talker 的键更短(`model.talker.llm.embed_tokens.weight` < `model.thinker.model.embed_tokens.weight`)。
- 解决:`_WEIGHT_ALIASES` 加 thinker 前缀精确键;`_resolve_key()` 改为**全部精确匹配优先于任何后缀匹配**。

**B3 ★★★ mrope 3 轴继承**
- 现象:导出的 draft 配置带 `mrope_section [16,28,4]`,vLLM 直接拒收;即使过校验,draft 训练用 1-D arange 位置,mrope 也会错旋转。
- 原因:thinker 文本 config 的 `rope_parameters` 是多模态 3 轴 mrope,被 draft 配置原样继承。
- 解决:训练时 `pop("mrope_section")`,强制 1-D default rope,**保留 rope_theta(1e6)**;dflash2 仓进一步做成 `_strip_draft_mrope()` 进 config 构建链(导出即生效)。

**B4 ★★★ 导出 config 被 transformers 覆盖**
- 现象:训练产物 config.json 的 architectures 变成模型类名,vLLM 不认。
- 原因:HF `save_pretrained` 自动把 architectures 盖成 `[ClassName]`。
- 解决:`SpeculatorModel.save_pretrained()` 覆写,保存后回填 `["Qwen3OmniDSparkModel"]` 并重写 config.json;另新增序列化字段 `use_aux_hidden_state=true`(vLLM 校验必需)。

**B5 ★★ mask token 与音频特殊 token 冲突**
- 现象:151669 与 `<|audio_start|>`(audio_start_token_id)撞号,噪声槽污染真实语义。
- 解决:mask token 换 151676。

**B6 ★★ target layer 选层深度不足**
- 现象:旧选层 `2 10 18 26 34` 只覆盖 71% 深度,缺 35–47 层语义层,接受率受限。
- 解决:`1 12 23 34 45`(抽取端自动追加第 48 层末层作 verifier_last_hidden)。

**B7 ★ max_anchors 过大浪费显存**
- 现象:3072 锚点 = 21504 个 draft 槽 ≈ 1.4GB logits 常驻浪费;ASR 短回复实际只用 ~30 锚点。
- 解决:降到 256。

### C. NPU 与多机工程

**C1 ★★★ NPU 上训练计时点即崩**
- 现象:训练第一步就 `INTERNAL ASSERT FAILED: Allocator for npu is not a DeviceAllocator`。
- 原因:torch_npu 分配器未实现 `torch.accelerator.memory_*` 要求的 DeviceAllocator 接口。
- 解决:新增 `accelerator_synchronize()/accelerator_memory_allocated()` 走 `torch.get_device_module()` 分发;trainer 计时改用之。

**C2 ★★ NFS 并发冷读打满带宽**
- 现象:多节点同时启动即出现 NPU runtime 内存分配超时。
- 原因:并发冷读 ~60GB verifier 权重,聚合 NFS 带宽饱和。
- 解决:NFS stagger——每节点加载模型前睡 `rank × 30s`;torchrun rendezvous 自动吸收错峰。

**C3 ★★ 全量图模式限制 / EE1023 流数超限**
- 现象:FULL 图模式有流/内存限制;并发过大触发 EE1023 "Too many streams are created"。
- 解决:server 统一 `FULL_DECODE_ONLY` + `--max-num-seqs 64` + `--max-cudagraph-capture-size 32`。

### D. 遗留未修(记录在案)

**D1 ★ 隐状态缓存注释与实现不符**
- 现象:脚本注释称"首取落盘、后续 epoch 复用",实际每个 epoch 都重新向抽取 server 请求,多 epoch 训练变慢。
- 原因:on-demand 生成的 handle **加载后即删**;`hs_{file_idx}.safetensors` 缓存只有 `generate-offline-data` CLI 会写,而管线脚本从未运行它。
- 修法方向:on-demand 命中时顺手写入缓存文件。

---

## 二、推理(serving)侧

### A. dspark 服务契约(vLLM 端)

**IA1 ★★★ `_validate_qwen3_omni_dspark` 硬校验全家桶**
- 现象:按通用 speculators 流程导出的 dspark checkpoint 无法 serve,报一连串校验错误。
- 原因:vLLM 对 Qwen3-Omni DSpark 逐条硬校验:`architectures` 必须是 **Qwen3OmniDSparkModel**;`block_size == num_speculative_tokens`;`target_hidden_size == hidden_size == 2048`;draft 注意力几何 == thinker(32/4/128);`target_layer_ids` 严格递增 ∈ [0,48);`use_aux_hidden_state is True`;`markov_head_type == "vanilla"`;`sample_from_anchor is True`;mask token ∈ 词表;`draft_vocab_size ∈ (0,152064]`;**禁止 mrope_section(必须 1-D rope)**。
- 解决:训练侧三件套(architectures + target_hidden_size 写入 / use_aux_hidden_state 字段 / save_pretrained 回填)+ rope 剥离;**已训出的旧 checkpoint** 用 `fix_draft_config.py` 修元数据字段(architectures/rope 等,留 .bak),训练相关字段(sample_from_anchor、markov、block_size 对齐)只校验不重写。
- 备注:vLLM `algos.py` 把 `aux_hidden_state_layer_ids` 映射成 `target_layer_ids` 时有 **i−1 语义偏移**,跨仓对账时注意。

**IA2 ★★ K / block_size / capture size 对齐**
- dspark `sample_from_anchor=True` → **K = block_size = 7**;`num_speculative_tokens` 必须 = 7;NPU 限制 `num_speculative_tokens + 1 ≤ 16`;图模式 capture sizes 必须是 **8(K+1)的倍数**并覆盖最大并发(8..160,建议扩到 8×最大并发,如 264)。

### B. 栈级问题(vllm / vllm-ascend,影响包括 dspark 在内的所有 spec 部署)

**IB1 ★★★ vllm ↔ vllm-ascend 版本错配(qsa_indexer)**
- 现象:模型加载即 ImportError,容器内同样炸。
- 原因:vllm-ascend main(11月17日左右的 pull)import `vllm.models.qwen4_exp.common.qsa_indexer`(上游重构**晚于 v0.33.0**),而 vllm 树在 544f182d 里该模块在 `nvidia/ops/` 下。
- 解决:vllm-ascend 回退到最后配对好的 **5fca54538**(与 v0.33.0 配对);规则:**每次 pull 后必查 `.github/vllm-release-tag.commit` 钉版文件,钉 commit,不追 main 头**。

**IB2 ★★ git pull 不更新编译产物**
- 现象:pull 后 Python 是新的,但行为像旧代码;或打包镜像后自编算子丢失。
- 原因:可编辑安装下,编译产物(`_cann_ops_custom/` 树内 aclnn 算子、`vllm_ascend_C` .so、`vllm/vllm-rs` rust 二进制)是**未跟踪文件**,pull/clone 都不会带上。
- 解决:csrc 变更必须重跑 `pip install -e .`;纯 Python 变更用零编译注册(`VLLM_TARGET_DEVICE=empty` / `COMPILE_CUSTOM_KERNELS=0`);**镜像打包必须 docker cp 全树**(保住未跟踪产物),不能 git clone 重建;基础镜像没有 cargo,vllm 树挪动需容器内重建 rust 前端。

**IB3 ★★ additional_config 拒绝自定义键**
- 现象:往 `additional_config` 塞自定义开关(如 decode_scheduling_times)直接报 pydantic `unexpected_keyword_argument`。
- 原因:vllm-ascend 的 `AscendConfig` 是 `extra="forbid"`,未知键一律拒。
- 解决:自定义开关改走**环境变量**(如 `VLLM_DECODE_SCHEDULING_TIMES=16`),或声明式地在 `ascend_config.py` 加字段。

**IB4 ★★ enable_adaptive_verification 并发死锁**
- 现象:机制上已接通(vllm 侧文档"only dspark"已过时,dflash2 也接了,Ascend 有补丁),但**并发下死锁**。
- 解决:弃用,生产配置不开,等上游修复。

**IB5 ★ 0.30 → 0.33 栈迁移差异**
- 0.30 时代 spec 模型必须 `enforce_eager`(无图模式);新栈 `FULL_DECODE_ONLY` 可用;`VLLM_USE_V2_MODEL_RUNNER` 不再需要(V2 已钉死,设 0 反而 raise)。

### C. 性能与效果

**IC1 ★★★ prefill 串行化 → 并发加速率悬崖**
- 现象:1→5→10 路,基线与投机版**每请求延迟增量完全相同**(+0.8/+0.9、+1.4/+1.4),加速率 2.0→1.23→1.22 悬崖后平台;dspark 出现同样悬崖(证明是共性问题,非 dflash2 缺陷)。
- 原因:边际成本是与 spec 无关的 prefill 串行化(音频编码 + prompt prefill 排队);根因是 `max_num_batched_tokens=2048` 默认值(910B 64GB 落在 70GiB 以下档位 + AsyncEngineArgs 的 ENGINE_CONTEXT 回退),chunked prefill 变成串行。
- 解决:`max_num_batched_tokens=8192`(验证日志出现 "Chunked prefill is enabled with max_num_batched_tokens=8192")+ `VLLM_DECODE_SCHEDULING_TIMES=16` 私有补丁(`run_busy_loop` 每 16 步才轮询输入队列,批量放行新请求,decode 不被打断);改完重测 5/10 路 TTFT 与延迟。

**IC2 ★★★ 近静音音频 → 接受率塌陷,投机反而变慢**
- 现象:20 条音频测试集中 9 条近静音/极低音量,并发下出现**负加速**。
- 原因:静音段 draft 分布与 verifier 难对齐,平均接受长度 E≈1.2–1.5,低于盈亏平衡(≈2–4,由 verify 8-token 成本决定)→ 每步净亏。
- 解决:输入侧 **VAD / 响度归一化**;清洗后并发收益转正(3 轮中位数:1 路 +56%、5 路 +31%、8–24 路 +15–37%)。

**IC3 ★★ 指标口径混乱(60% 接受率 vs 6.5 平均接受长度)**
- 现象:两个数字同时上报,但数学上互斥:60% 逐位置接受率只支撑 EAL≈2.5,EAL 6.5 需逐位置 ≈90%。
- 原因:训练侧三种指标口径不同——逐位置 greedy acc / full_acc / EAL(块内连续正确长度+1 bonus,上限 8)。
- 解决:对账两条数字的出处日志,统一口径后再下结论。(待办)

---

## 三、0.30 → 0.33 栈升级中的关键性能修复(vllm / vllm-ascend)

> 老栈:vllm-ascend v0.30.0(fork 为 v0.30.0-2)+ vllm v0.30.0;新栈:vllm 544f182d(v0.33.0)+ vllm-ascend main@5fca54538。窗口内 vllm-ascend 共 **850 个提交**,下面是按本项目负载(Qwen3-Omni 30B-A3B ASR、TP=4、910B/Atlas A2、dspark/dflash2 投机)筛出的高影响修复——升级或回移植后,性能出现台阶式提升的正是这批。

### A. 接受率修复类(不改,draft 就是错的,投机白干)

**A1 ★★★ vllm-ascend #20002(3fa30d286)DFlash 系 RoPE:上下文 K 未旋转就写入了 draft KV cache**
- 机理:上游 DFlash 用原地算子 `ops.rotary_embedding`,在写 KV cache 前旋转 context K;Ascend 没有原地算子,补丁改调 `rotary_emb`,但该算子是**返回** (rotated_q, rotated_k),补丁把返回值丢了 → **未旋转的 context K 进了 draft cache,query 侧却正常旋转** → 位置编码错配,draft 接受长度崩塌(PR 实测记录:Qwen3.8-27B + DSpark 接受长度塌陷)。
- 与本项目关系:dspark/dflash/dflash2 全家族共用这条 KV 注入路径;**这就是 0.30 fork 上手工回移植的那个修复(fork 提交 d71bbf2b8)**,回移植后接受率与端到端性能台阶式恢复——"一改性能就跳"的第一实锤。

**A2 ★★ vllm-ascend #20446(9c622215b)DFlash2 的 draft 后处理钩子在 MRV2 加载器中被跳过**
- `load_draft_model` 提前返回,跳过 draft 投影 / 共享 embedding-head 对齐的 post_process → 接受率可塌到近零(target 用 QuaRot 量化时必现;bf16 下一般不受影响,但属同类隐患)。

### B. draft 前向加速类(投机步成本直接下降)

**B1 ★★★ vllm-ascend #19512(56af62b51)DFlash2 全 ACL 图起草(MRV2)**
- draft 全管线(骨干 + 候选选择 + proposal-cache 更新)进 ACL 图捕获/重放,此前 draft 只能 eager。这是 0.30 时代"spec 必须 enforce_eager"解除后的核心收益,decode 步成本台阶式下降。

**B2 ★★★ vllm-ascend #17263(1e1541098)+ #19550(e46e458ae)DSpark 上下文 WKV 投影堆叠/合并 + RoPE 查找复用**
- 原实现:每个 draft 层对同一份 context states 各做一次小 WKV 投影 → 一串小 GEMM,NPU 利用率低;合并为一个 `MergedColumnParallelLinear` 大 GEMM(移植自上游 vllm#54674)并复用 RoPE 查表。dspark draft 前向(KV 注入路径正是热点)显著提速。

**B3 ★★★ vllm #59511(388a610dfb)DFlash 的 context combine 与 anchor 操作进 draft 图**
- 上游 vllm 侧把 DFlash 上下文合并/anchor 捕获进 draft CUDA graph,削减每步 host 与 launch 开销;与 B1 双端图化,互相配套。

**B4 ★ vllm-ascend #16542(8a8e1e05e)`build_dspark_swa_indices` 融合为单 Triton 核**
- 原为 12 算子 / 24 次 kernel launch 的 eager 链,decode 步长下是 launch 瓶颈;融合后单次 launch,接入 eager 与 ACL graph 双路径。对使用滑动窗口非因果层的 dflash2 尤其相关。

**B5 ★ vllm 小优化包(每步开销削减)**
- #61451 短 draft 跳过 bonus-logit 归约(K=7 直接受益);#59260 预热 top-k/top-p 与 greedy rejection 核(我们的 greedy 提案直接相关);#61640 请求准入跳过空 draft-token 重置;#62784 无请求可用 draft 的步直接跳过起草。

### C. 基线 / prefill / 调度类(基线与投机共同受益)

**C1 ★★ vllm-ascend #15571(dff92a6d3)多模态 encoder(音频塔)进 ACL 图(MRV2)**
- Qwen3-Omni 的音频编码器随 encoder 图模式加速,PR 实测 TTFT −4.8%;音频占大头的 ASR prefill(见 IC1)收益更大。

**C2 ★★ vllm-ascend #20265(e45ee5e89)NPU 融合采样算子 `npu_top_k_top_p`**
- 替换 Triton sort-and-mask 采样核,兼容 A2/A3/A5;每步采样开销下降,全词表 greedy 同样受益。

**C3 ★★ vllm-ascend #19000(53324b9dd)Atlas A2(910B)大 bf16 TP all-reduce 的 int8 量化(opt-in)**
- prefill 阶段 o_proj / MoE combine 的 all-reduce 通信量减半;PR 实测 TP4 MoE 场景通信占 stage 时间 ~16%。与本项目 TP=4 + 音频长 prefill 高度匹配,需显式开启。

**C4 ★★ vllm #59468(7cd7982dfd)调度器不再为 DFlash/DSpark draft 预留 token 预算**
- 释放调度器 token budget → 实际批容量上升,并发吞吐受益。

**C5 ★★ vllm #60553(1641765ffb)encoder cache 与 drafter look-ahead 死锁修复**
- 多模态 + 投机并用时的 encoder cache 死锁(音频输入 + spec 的必踩路径),修复后高并发稳定。

**C6 ★ vllm-ascend #20097(c3c48aa99)移除 Model Runner V1**
- V2 唯一化:spec 图模式、encoder 图、V2 采样路径共同的基础(即新栈"VLLM_USE_V2_MODEL_RUNNER 不再需要 / 设 0 反而报错"的来源)。

> 备忘:该窗口内 adaptive verification 仍在演进(vllm-ascend #20361 dspark 接入、#21446 移除过时的 DP 同步 workaround),但我们实测并发死锁(见 IB4),维持弃用。

---

## 四、经验沉淀

1. **契约先行**:训练前先读 vLLM 端 `_validate_qwen3_omni_dspark`,契约字段(架构名 / rope / 元数据)在训练管线里一次解决,别事后手改 checkpoint。
2. **版本配对钉 commit**:vllm / vllm-ascend / speculators / transformers 四方版本是联动体;pull 必查 pin 文件;镜像全走 docker cp 全树 + 零编译注册。
3. **数据质量先于算法调参**:两个最大收益(中文词表、静音音频)都来自数据侧而非模型侧。
4. **换栈先跑文本冒烟管线**(ultrachat 5k,3 层配方),确认端到端后再上音频多模态。
5. **多机工程三件套**:NFS stagger、NFS flag barrier + 陈旧标志守卫、确定性分片(idx % N == rank)。
6. **栈升级的性能收益要逐项归因**:0.30→0.33 窗口 850 个提交里真正击中我们负载的是少数(第三节 15 项);升级前先 grep changelog / git log --grep,升级后用同一数据集对照基线,防止把上游修复的效果误当自己的调参。
