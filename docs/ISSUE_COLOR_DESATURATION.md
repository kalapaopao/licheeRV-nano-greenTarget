# 未解决问题：画面色彩饱和度异常偏低（远处目标发灰）

> 状态：**未解决**，已排除多项原因，需要外部协助判断。
> 记录日期：2026-12-06
> 平台：LicheeRV Nano（SG2002，RISC-V C906）+ GC4653，官方镜像（Buildroot，内核 5.10.4-tag-）

---

## 一、现象

网页预览（MJPEG，`http://10.133.124.1:8081/`）和录像里，**颜色整体偏淡**：

- **近处**大色块：颜色能看出来，但明显发灰、不鲜艳
- **远处**小目标：几乎完全是灰色，看不出颜色
- 画面里红色、蓝色、绿色等本应鲜艳的物体，颜色都像蒙了一层灰

用户描述：「离得近的可以看，离得远的就是出现颜色偏移的问题」
另有反馈「颜色好像有错位」，但实测**未测到错位**（见下）。

**关键：检测功能不受影响。** 绿灯检测只用 Y（亮度）平面，所以这个色彩问题不影响打靶精度，只影响观感和人工判读。

---

## 二、实测数据（客观测量）

用 Python + numpy 对板端 `snapshot.jpg` 做统计（1088×720，转 YCbCr 后分析）：

| 指标 | 实测值 | 正常参考 |
|---|---|---|
| 色度强度均值（`sqrt((Cb-128)²+(Cr-128)²)`） | **2.47** | 彩色画面通常 10~30 |
| 色度中位数 | **2.00** | — |
| 色度最大值 | **29.2** | 鲜艳画面可达 100+ |
| 色度 > 10 的像素占比 | 4.60% | — |
| 色度 > 15 的像素占比 | 2.51% | — |
| 色度 > 25 的像素占比 | **0.01%** | — |
| 色度 > 40 的像素占比 | **0.00%** | — |

**结论：整幅画面几乎没有饱和的颜色，色度被压得极低。**

### 关于「错位」的测量

用 Y 与 Cb/Cr 的水平梯度互相关，在色度变化明显的区域找偏移量：

```
色度相对亮度的水平偏移: 中位 0 像素, 均值 0.08, 众数 -2
```

**没有测到系统性偏移。** 所以「颜色错位」的描述更可能是「颜色淡到边缘发虚」造成的视觉印象，不是真正的像素错位。

### JPEG 编码参数

解析 SOF0 段：

```
SOF0: 1088x720, 3 个分量
   分量 1 (Y):  采样 2x2  => 4:2:0
   分量 2 (Cb): 采样 1x1  => 4:4:4
   分量 3 (Cr): 采样 1x1  => 4:4:4
```

即 **YUV 4:2:0**，色度分辨率是亮度的 1/4。这是编码器的固定行为，本身正常，但会放大「远处小色块被平均成灰色」的现象。

---

## 三、已排除的原因

### 1. 曝光/增益不足 —— 已排除

板上当前配置（用户手动设定，已确认保留）：

```yaml
exposure_mode: manual
manual_exposure_us: 7000
manual_analog_gain_x1024: 2048
manual_digital_gain_x1024: 2048
manual_isp_gain_x1024: 2048
```

启动日志确认生效：`RUN_CONFIG mode=manual exposure_us=7000 gain=2048,2048,2048`。

对比：默认 3000 µs / 1024 时画面更暗更灰，调到 7000/2048 后有改善但仍偏灰。**说明曝光有影响，但不是根本原因。**

### 2. 排线接触不良 —— 已排除

用户重新插拔 MIPI 排线后，画面无变化。

### 3. 画幅裁剪导致的色度错位 —— 已排除（且无法实验）

怀疑点：VI 从 1280×720 裁到 1088×720，偏移 x=96 像素 = 48 个色度采样，怀疑 UV 平面没跟着偏移。

**实验结果：`cam_crop_width: 1280`（不裁剪）时 `vi_init rc=-1`，相机根本初始化失败。**

```
POOL_SIZE 1280x720 sys_init_rc=0
ISP Vipipe(0) Allocate ...
[SAMPLE_COMM_VI_StartMIPI]-494: sensor 0 stDevAttr.devno 0
STEP vi_init rc=-1
CAMERA_EXITED_EARLY
```

**这块板子的 VI 只能在裁剪模式下工作，1088 是硬性前提，不能关裁剪做对比。**

同时，上面的梯度互相关测量也显示没有色度偏移。

### 4. 我改的代码 —— 已排除

对比改动前后的配置值，曝光/增益/画质参数完全一致。本次改动只涉及：
- 配置拆分成 5 个模块文件（键名不变）
- 移除 Wi-Fi 相关逻辑
- `camera.cpp` 里 HTTP 绑定地址简化为 `INADDR_ANY`

**均不涉及色彩处理。** 用户反馈这是「历史遗留问题」，在本次改动前就存在。

### 5. 色彩参数被代码覆盖 —— 已确认代码里没有设置

搜索整个 `src/` 目录，**代码从未调用过以下 ISP 接口**：

- `CVI_ISP_SetSaturation` / 任何饱和度设置
- `CVI_ISP_SetCCM` / 任何色彩校正矩阵设置
- `CVI_ISP_SetGamma` / 任何 Gamma 设置
- `CVI_ISP_SetColorTemp`

代码对 ISP 的调用**仅有**：

| 接口 | 用途 | 位置 |
|---|---|---|
| `CVI_ISP_SetExposureAttr` | 手动曝光/增益 | `camera.cpp:964, 1000` |
| `CVI_ISP_SetBlackLevelAttr` | 黑电平（256,256,256,256） | `camera.cpp:1012` |
| `CVI_ISP_SetPubAttr` | 帧率 | `camera.cpp:1030` |
| `CVI_ISP_SetTNRAttr` | 仅调试开关触发 | `camera.cpp:1038` |
| `CVI_ISP_SetDPDynamicAttr` / `DPStaticAttr` | 仅调试开关触发 | `camera.cpp:1048, 1054` |

**所以饱和度、CCM、Gamma 全部来自 PQ bin 文件。**

---

## 四、当前最可疑的方向

### 4.1 PQ bin 与传感器模式不匹配（首要怀疑）

板端 PQ 参数文件：

```
/mnt/cfg/param/sipeed_gc4653_30fps_202403261356.bin   222114 字节
```

**注意文件名里的 `30fps`。** 而实际运行在 **720P@80fps** 模式（36MHz 时钟 + `720P_60FPS` 寄存器表）。

这个 bin 是给 **30fps / 可能是 4M(2560×1440) 分辨率** 调的 ISP 参数。如果它被加载到 720P 模式下：

- 白平衡增益、CCM 矩阵都是按 30fps 4M 模式的 sensor 响应调的
- 在 720P 模式下 sensor 的响应曲线不同，同一套 CCM/饱和度就会让颜色明显偏淡
- 而且 720P 是裁剪+降采样输出，色彩处理链路本就不同

**这可以解释为什么「怎么调曝光都偏灰」——因为色彩处理参数本身就不匹配。**

### 4.2 代码里 `cmos_get_isp_default` 只设置了噪声标定

`src/sensor/gc4653_cmos.c:437`：

```c
static CVI_S32 cmos_get_isp_default(VI_PIPE ViPipe, ISP_CMOS_DEFAULT_S *pstDef)
{
	UNUSED(ViPipe);
	memset(pstDef, 0, sizeof(ISP_CMOS_DEFAULT_S));
	memcpy(pstDef->stNoiseCalibration.CalibrationCoef,
		&g_stIspNoiseCalibratio, sizeof(ISP_CMOS_NOISE_CALIBRATION_S));
	return CVI_SUCCESS;
}
```

**整个结构体先 memset 成 0，然后只填了噪声标定。** 这意味着：

- `pstDef->stCcm`（色彩校正矩阵）全 0
- `pstDef->stSaturation`（饱和度）全 0
- `pstDef->stGamma`（Gamma）全 0
- 其它所有 ISP 默认参数全 0

如果这些 0 值被 ISP 采纳（而不是被 PQ bin 覆盖），CCM 全 0 会导致颜色严重失真/去饱和。

**这是第二个强怀疑点。** 需要确认：
1. `cmos_get_isp_default` 的返回值是否真的被 ISP 使用
2. PQ bin 的加载是否在 `cmos_get_isp_default` 之后、能否完整覆盖这些 0 值
3. 原厂 sample 代码里这个函数是否填了完整的默认参数

### 4.3 需要确认的信息

| 待确认 | 怎么查 |
|---|---|
| PQ bin 到底有没有加载成功 | 启动日志里 `cvi_bin_isp message` / `PQBIN message` 段（之前见过，需确认 md5 和 sensorName） |
| 加载的是哪个 bin | `CVI_BIN_GetBinName` 的返回值 |
| 30fps 的 bin 用在 80fps 模式会怎样 | 换用 4M30fps 模式对比色彩 |
| CCM/饱和度当前实际值 | 调 `CVI_ISP_GetCCMAttr` / `GetSaturationAttr` 读回来看 |
| 原厂 GC4653 sample 的 `cmos_get_isp_default` 实现 | 查 SDK 原始 sample 代码（本机 SDK 是裁剪版，可能没有） |

---

## 五、建议的验证步骤（给接手的人）

按成本从低到高：

1. **读回当前 ISP 的 CCM 和饱和度**
   在 `camera.cpp` 里加几行 `CVI_ISP_GetCCMAttr` / `CVI_ISP_GetSaturationAttr` 打印，看实际值是不是全 0 或极端值。**这一步最快，能直接定位是「参数没加载」还是「参数值不对」。**

2. **确认 PQ bin 加载结果**
   抓完整启动日志里 `cvi_bin_isp message` 那一段，确认 `md5`、`sensorName`、`commitId`。

3. **对比 4M30fps 模式**
   设 `SENSOR_4M30` 环境变量（代码里有这个开关，`camera.cpp:785`）跑一次，看色彩是否正常。如果 30fps 下色彩正常，就坐实「PQ bin 与 80fps 模式不匹配」。

4. **手动设一组饱和度和 CCM**
   用 `CVI_ISP_SetSaturationAttr` 把饱和度调到 50（默认通常 50，范围 0-100），看画面有没有变化。如果完全没变化，说明这个接口被 PQ bin 锁死或调错了通道。

5. **检查 `cmos_get_isp_default`**
   对照原厂 sample，确认是不是漏填了 CCM/饱和度/Gamma 的默认值。

---

## 六、相关文件位置

| 文件 | 说明 |
|---|---|
| `src/camera.cpp:960-1060` | ISP 参数设置的全部代码（曝光、黑电平、调试开关） |
| `src/sensor/gc4653_cmos.c:437` | `cmos_get_isp_default`（memset 0 只填噪声标定） |
| `src/sensor/gc4653_cmos.c:414` | `cmos_get_awb_default`（只设了 `u16InitGgain=1024`） |
| `src/common/sample_common_bin.c:17` | `SAMPLE_COMM_BIN_ReadParaFrombin`（PQ bin 加载入口） |
| `config/camera.yaml` | 曝光/增益/画质/裁剪配置 |
| `/mnt/cfg/param/sipeed_gc4653_30fps_202403261356.bin` | 板端 PQ 参数（30fps 版） |

---

## 七、环境信息

- 板子：LicheeRV Nano（SG2002），内核 `5.10.4-tag-`，Buildroot
- 传感器：GC4653，运行在 `GCORE_GC4653_MIPI_720P_60FPS_10BIT` + 36MHz 时钟 → 实测 80fps
- VI：1280×720 输入，裁剪到 1088×720（x 偏移 96），NV21，compress mode = 1 (SEG)
- VENC：硬件 JPEG，quality 80
- SDK：CVITEK middleware v2（Xuantie-900 gcc 10.2.0 musl 工具链）
- 依赖库：板端 `/mnt/system/usr/lib` 自带（`libisp.so`、`libisp_algo.so`、`libae.so`、`libawb.so`、`libcvi_bin.so`、`libcvi_bin_isp.so` 等）
