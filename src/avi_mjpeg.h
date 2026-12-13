// Standalone MJPEG AVI muxer. It reuses the exact JPEG bitstream sent to the web preview.
// No additional sensor acquisition, encoder channel, or ffmpeg process.
#pragma once
#include <cstdio>
#include <cstdint>
#include <cstring>
#include <ctime>
#include <string>
#include <vector>
#include <unistd.h>

#include "diag.h"

class AviMjpegWriter {
    struct Entry { uint32_t offset, size; };
    FILE* file_ = nullptr;
    std::string path_;
    std::vector<Entry> index_;
    long movi_size_pos_ = 0;
    long movi_fourcc_pos_ = 0;
    long avih_us_pos_ = 0;
    long avih_bps_pos_ = 0;
    long avih_frames_pos_ = 0;
    long strh_rate_pos_ = 0;
    long strh_length_pos_ = 0;
    // 画幅。以前写死 1280x720；VI 做宽度裁剪后必须跟着变，否则 AVI 头与实际帧
  // 尺寸不符，播放器会花屏或直接打不开。
  int w_ = 1280, h_ = 720;
  uint64_t first_pts_ = 0, last_pts_ = 0;
    uint32_t max_frame_ = 0;
    bool failed_ = false;
    static bool put(FILE* f, const void* bytes, size_t n) {
        return fwrite(bytes, 1, n, f) == n;
    }
    static bool four(FILE* f, const char* s) { return put(f, s, 4); }
    static bool u16(FILE* f, uint16_t n) {
        unsigned char b[2] = {static_cast<unsigned char>(n),
                              static_cast<unsigned char>(n >> 8)};
        return put(f, b, 2);
    }
    static bool u32(FILE* f, uint32_t n) {
        unsigned char b[4] = {static_cast<unsigned char>(n),
                              static_cast<unsigned char>(n >> 8),
                              static_cast<unsigned char>(n >> 16),
                              static_cast<unsigned char>(n >> 24)};
        return put(f, b, 4);
    }
    bool patch(long offset, uint32_t value) {
        return fseek(file_, offset, SEEK_SET) == 0 && u32(file_, value);
    }
    // 打开一个新的 AVI。
    //   base 非空：文件名用 <base>.avi（会话模式，固定叫 video.avi，便于和数据放同一目录）
    //   base 为空：文件名用 gc4653_<时间戳>_<pid>.avi（连续模式，保留原行为）
    bool start(const std::string& directory, const std::string& base = std::string()) {
        if (base.empty()) {
            char stamp[32] = {};
            time_t t = time(nullptr);
            struct tm tmv{};
            localtime_r(&t, &tmv);
            strftime(stamp, sizeof(stamp), "%Y%m%d_%H%M%S", &tmv);
            path_ = directory + "/gc4653_" + stamp + "_" + std::to_string(static_cast<long>(getpid())) + ".avi";
        } else {
            path_ = directory + "/" + base + ".avi";
        }
        file_ = fopen(path_.c_str(), "wb");
        if (!file_) { perror("RECORDING_OPEN_FAILED"); return false; }
        // Each AVI has its own offsets, timing and frame sizes.
        index_.clear();
        first_pts_ = last_pts_ = 0;
        max_frame_ = 0;
        bool ok = true;
        ok &= four(file_, "RIFF") && u32(file_, 0) && four(file_, "AVI ");
        ok &= four(file_, "LIST");
        long hdrl_size = ftell(file_);
        ok &= u32(file_, 0) && four(file_, "hdrl");
        ok &= four(file_, "avih") && u32(file_, 56);
        avih_us_pos_ = ftell(file_);
        ok &= u32(file_, 12500);  // replaced with the measured encoded FPS on close
        avih_bps_pos_ = ftell(file_);
        ok &= u32(file_, 0) && u32(file_, 0) && u32(file_, 0x10);
        avih_frames_pos_ = ftell(file_);
        ok &= u32(file_, 0) && u32(file_, 0) && u32(file_, 1);
        ok &= u32(file_, 0) && u32(file_, static_cast<uint32_t>(w_)) && u32(file_, static_cast<uint32_t>(h_));
        for (int i = 0; i < 4; ++i) ok &= u32(file_, 0);
        ok &= four(file_, "LIST");
        long strl_size = ftell(file_);
        ok &= u32(file_, 0) && four(file_, "strl");
        ok &= four(file_, "strh") && u32(file_, 56);
        ok &= four(file_, "vids") && four(file_, "MJPG");
        ok &= u32(file_, 0) && u16(file_, 0) && u16(file_, 0);
        ok &= u32(file_, 0) && u32(file_, 1000);
        strh_rate_pos_ = ftell(file_);
        ok &= u32(file_, 80000) && u32(file_, 0);
        strh_length_pos_ = ftell(file_);
        ok &= u32(file_, 0) && u32(file_, 0) && u32(file_, 0xffffffff) && u32(file_, 0);
        ok &= u16(file_, 0) && u16(file_, 0) &&
             u16(file_, static_cast<uint16_t>(w_)) && u16(file_, static_cast<uint16_t>(h_));
        ok &= four(file_, "strf") && u32(file_, 40);
        ok &= u32(file_, 40) && u32(file_, static_cast<uint32_t>(w_)) && u32(file_, static_cast<uint32_t>(h_));
        ok &= u16(file_, 1) && u16(file_, 24) && four(file_, "MJPG");
        ok &= u32(file_, static_cast<uint32_t>(w_) * static_cast<uint32_t>(h_) * 3u);
        for (int i = 0; i < 4; ++i) ok &= u32(file_, 0);
        long strl_end = ftell(file_);
        ok &= patch(strl_size, static_cast<uint32_t>(strl_end - strl_size - 4));
        ok &= fseek(file_, strl_end, SEEK_SET) == 0;
        long hdrl_end = ftell(file_);
        ok &= patch(hdrl_size, static_cast<uint32_t>(hdrl_end - hdrl_size - 4));
        ok &= fseek(file_, hdrl_end, SEEK_SET) == 0;
        ok &= four(file_, "LIST");
        movi_size_pos_ = ftell(file_);
        ok &= u32(file_, 0) && four(file_, "movi");
        movi_fourcc_pos_ = ftell(file_) - 4;
        if (!ok) { perror("RECORDING_HEADER_FAILED"); failed_ = true; return false; }
        if (gt::diag(gt::kDiagAvi)) {
            printf("RECORDING_STARTED file=%s format=MJPEG_AVI size=%dx%d\n", path_.c_str(), w_, h_);
        }
        return true;
    }
public:
    // 显式开一个文件（会话模式：<会话目录>/video.avi）
    bool open_named(const std::string& dir, const std::string& base) {
        if (file_) finish();
        failed_ = false;
        return start(dir, base);
    }
    // 设定录像画幅（必须在 open 之前调用）。VI 裁剪后帧尺寸变小，这里要同步。
    void set_dimensions(int w, int h) {
        if (w > 0 && h > 0) { w_ = w; h_ = h; }
    }
    bool is_open() const { return file_ != nullptr; }
    const std::string& path() const { return path_; }
    size_t frames() const { return index_.size(); }
    // 诊断用：当前已写字节数（ftell）与是否失败。
    // 出事时能立刻区分「文件根本没开」「开了但没写进去」「写了但没 flush」。
    long bytes_written() const {
        if (!file_) return -1;
        long p = ftell(file_);
        return p < 0 ? -1 : p;
    }
    bool failed() const { return failed_; }
    // 验收用：索引条目数（应等于 frames()）。AVI 头里的 idx1 条数必须和它一致，
    // 否则播放器能打开但拖动/跳帧会错位。台架测试逐条核对时用这个。
    size_t index_size() const { return index_.size(); }
    // 验收用：movi 起点相对文件头的偏移（idx1 里的 offset 都以它为基准）
    long movi_fourcc_pos() const { return movi_fourcc_pos_; }
    bool write(const std::string& dir, const unsigned char* jpeg, size_t len, uint64_t pts) {
        if (failed_) return false;
        if (!file_ && !start(dir)) { failed_ = true; return false; }        // RIFF/AVI 1.0 uses 32-bit offsets. Stop before it can overflow.
        long pos = ftell(file_);
        if (pos < 0 || pos > 3500000000LL || len > 2000000 || index_.size() >= 200000u) {
            fprintf(stderr, "RECORDING_LIMIT_REACHED file=%s\n", path_.c_str());
            failed_ = true;
            return false;
        }
        if (!four(file_, "00dc") || !u32(file_, static_cast<uint32_t>(len)) ||
            !put(file_, jpeg, len) || ((len & 1u) && !u16_padding())) {
            perror("RECORDING_WRITE_FAILED");
            failed_ = true; return false;
        }
        index_.push_back({static_cast<uint32_t>(pos - movi_fourcc_pos_),
                          static_cast<uint32_t>(len)});
        if (index_.size() == 1) first_pts_ = pts;
        last_pts_ = pts;
        if (len > max_frame_) max_frame_ = static_cast<uint32_t>(len);
        // 定期把 stdio 缓冲刷到磁盘。
        // 为什么必须这么做：fopen 用的是块缓冲（默认 4~64KB），如果进程被 SIGTERM/
        // SIGKILL 直接干掉，缓冲区里的数据全部丢失，文件停在 0 字节 —— 实测踩过：
        // close_reason=retriggered/shutdown 的会话 video.avi 都是 0 字节，而
        // video_frames.csv（另一个 fd，写后 fdatasync）却有几百行，两边完全对不上。
        // 每 32 帧（80fps 下约 0.4 秒）flush 一次，代价可忽略，被强杀最多丢 0.4 秒。
        if ((index_.size() & 31u) == 0u) {
            if (fflush(file_) != 0) {
                perror("RECORDING_FLUSH_FAILED");
                failed_ = true; return false;
            }
        }
        return true;
    }
    bool u16_padding() { const unsigned char zero = 0; return put(file_, &zero, 1); }
    bool finish() {
        if (!file_) return !failed_;
        long end_movi = ftell(file_);
        bool ok = !failed_ && end_movi > 0;
        if (ok) {
            ok &= patch(movi_size_pos_, static_cast<uint32_t>(end_movi - movi_size_pos_ - 4));
            ok &= fseek(file_, end_movi, SEEK_SET) == 0;
            ok &= four(file_, "idx1") && u32(file_, static_cast<uint32_t>(index_.size() * 16));
            for (const auto& entry : index_) {
                ok &= four(file_, "00dc") && u32(file_, 0x10) &&
                      u32(file_, entry.offset) && u32(file_, entry.size);
                if (!ok) break;
            }
            long end_file = ftell(file_);
            double fps = 80.0;
            if (index_.size() > 1 && last_pts_ > first_pts_) {
                fps = (index_.size() - 1) * 1000000.0 / (last_pts_ - first_pts_);
                if (fps < 5 || fps > 120) fps = 80.0;
            }
            uint32_t rate = static_cast<uint32_t>(fps * 1000.0 + 0.5);
            ok &= patch(avih_us_pos_, static_cast<uint32_t>(1000000.0 / fps + 0.5));
            ok &= patch(avih_bps_pos_, static_cast<uint32_t>(max_frame_ * fps));
            ok &= patch(avih_frames_pos_, static_cast<uint32_t>(index_.size()));
            ok &= patch(strh_rate_pos_, rate);
            ok &= patch(strh_length_pos_, static_cast<uint32_t>(index_.size()));
            ok &= patch(4, static_cast<uint32_t>(end_file - 8));
            ok &= fflush(file_) == 0;
            if (ok && gt::diag(gt::kDiagAvi)) {
                printf("RECORDING_SAVED file=%s frames=%zu fps=%.3f bytes=%ld\n",
                       path_.c_str(), index_.size(), fps, end_file);
            }
        }
        if (fclose(file_) != 0) ok = false;
        file_ = nullptr;
        if (!ok) fprintf(stderr, "RECORDING_FINALIZE_FAILED file=%s\n", path_.c_str());
        return ok;
    }
    ~AviMjpegWriter() { if (file_) finish(); }
};
