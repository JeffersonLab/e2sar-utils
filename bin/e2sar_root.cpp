#include "file_processor.hpp"
#include <TFile.h>
#include <TTree.h>
#include <TROOT.h>
#include <boost/program_options.hpp>
#include <iostream>
#include <vector>
#include <string>
#include <memory>
#include <cstdlib>
#include <chrono>
#include <thread>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <fcntl.h>
#include <unistd.h>
#include <sstream>
#include <iomanip>
#include <atomic>
#include <signal.h>
#include <future>
#include <filesystem>
#include <algorithm>
#include <condition_variable>
#include <deque>
#include <map>
#include <set>
#include <fstream>
#include <mutex>

namespace po = boost::program_options;

// Global flag for signal handling
std::atomic<bool> keep_receiving{true};

// Signal handler for Ctrl+C
void signalHandler(int signal) {
    if (signal == SIGINT) {
        std::cout << "\nReceived interrupt signal, stopping..." << std::endl;
        keep_receiving = false;
    }
}

// Format filename using pattern and event number
// Supports patterns like "event_{:08d}.dat" or "data_{:06d}.bin"
std::string formatFilename(const std::string& pattern, uint64_t event_num) {
    std::ostringstream oss;
    size_t pos = 0;

    while (pos < pattern.size()) {
        size_t start = pattern.find("{:", pos);
        if (start == std::string::npos) {
            oss << pattern.substr(pos);
            break;
        }

        oss << pattern.substr(pos, start - pos);

        size_t end = pattern.find("}", start);
        if (end == std::string::npos) {
            oss << pattern.substr(start);
            break;
        }

        std::string format_spec = pattern.substr(start + 2, end - start - 3);

        int width = 0;
        char fill_char = '0';
        if (format_spec.size() >= 2) {
            if (format_spec[0] == '0') {
                fill_char = '0';
                width = std::stoi(format_spec.substr(0, format_spec.size() - 1));
            } else {
                width = std::stoi(format_spec.substr(0, format_spec.size() - 1));
            }
        }

        oss << std::setfill(fill_char) << std::setw(width) << event_num;
        pos = end + 1;
    }

    return oss.str();
}

// Write data to memory-mapped file
bool writeMemoryMappedFile(const std::string& filename, const uint8_t* data, size_t size) {
    int fd = open(filename.c_str(), O_RDWR | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) {
        std::cerr << "Error creating file " << filename << ": " << strerror(errno) << std::endl;
        return false;
    }

    if (ftruncate(fd, size) < 0) {
        std::cerr << "Error resizing file " << filename << ": " << strerror(errno) << std::endl;
        close(fd);
        return false;
    }

    void* mapped = mmap(nullptr, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (mapped == MAP_FAILED) {
        std::cerr << "Error memory-mapping file " << filename << ": " << strerror(errno) << std::endl;
        close(fd);
        return false;
    }

    memcpy(mapped, data, size);

    if (msync(mapped, size, MS_SYNC) < 0) {
        std::cerr << "Warning: msync failed for " << filename << ": " << strerror(errno) << std::endl;
    }

    munmap(mapped, size);
    close(fd);
    return true;
}

static bool readAll(int fd, void* buf, size_t n) {
    auto* p = static_cast<uint8_t*>(buf);
    while (n > 0) {
        ssize_t r = read(fd, p, n);
        if (r <= 0) return false;
        p += r; n -= r;
    }
    return true;
}

// ── Send-side accounting, in-flight limit, fan-out ───────────────────────────
//
// Every batch read from a child's pipe goes into one heap buffer that E2SAR sends
// `copies` times (--repeat N; 1 otherwise). E2SAR only reads the payload and calls the
// callback once per queued copy after _send(), so the buffer is shared through a
// reference count and freed by the callback of the last copy.
//
// The in-flight limit (--max-inflight) caps how many batch buffers are queued to E2SAR
// and not yet fully sent. A reader thread takes a slot before reading the next batch
// off its pipe; when none is free it blocks, its pipe fills, the child blocks in
// write() and stops reading ROOT, and the round (and the next fork) waits. Without
// this, nothing pushes back when --rate is not set: E2SAR's dispatcher moves events
// into its thread pool's unbounded queue as fast as they arrive.

// Counters for what was queued to and sent by the Segmenter. "Sent" means the E2SAR
// callback for that copy ran, i.e. _send() returned; failed frames are counted by
// E2SAR in getSendStats().errCnt.
struct SendCounters {
    std::atomic<uint64_t> copies_queued{0};
    std::atomic<uint64_t> copies_sent{0};
    std::atomic<uint64_t> bytes_sent{0};
};

class InflightLimiter {
public:
    explicit InflightLimiter(uint32_t limit) : limit_(limit) {}

    void acquire() {
        std::unique_lock<std::mutex> lk(m_);
        cv_.wait(lk, [this] { return inflight_ < limit_; });
        ++inflight_;
    }
    void release() {
        {
            std::lock_guard<std::mutex> lk(m_);
            --inflight_;
        }
        cv_.notify_one();
    }
    uint32_t current() const {
        std::lock_guard<std::mutex> lk(m_);
        return inflight_;
    }
    uint32_t limit() const { return limit_; }

private:
    const uint32_t          limit_;
    uint32_t                inflight_{0};
    mutable std::mutex      m_;
    std::condition_variable cv_;
};

// One batch shared by all of its copies. Copyable as a raw pointer, which is what
// boost::any needs for the E2SAR callback argument.
struct SharedBatch {
    uint8_t*              data;
    uint64_t              nbytes;
    std::atomic<uint32_t> refs;
    InflightLimiter*      limiter;
    SendCounters*         counters;
};

// Drop `n` references; the last one frees the buffer and returns the in-flight slot.
static void releaseRefs(SharedBatch* b, uint32_t n) {
    if (n == 0) return;
    if (b->refs.fetch_sub(n) == n) {
        delete[] b->data;
        b->limiter->release();
        delete b;
    }
}

// E2SAR callback: runs once per queued copy, on a send worker thread, after _send().
static void onCopySent(boost::any a) {
    auto* b = boost::any_cast<SharedBatch*>(a);
    b->counters->copies_sent.fetch_add(1);
    b->counters->bytes_sent.fetch_add(b->nbytes);
    releaseRefs(b, 1);
}

static const int PIPE_MAX_RETRIES = 10000;

bool parentReaderLoop(int pipe_read_fd, e2sar::Segmenter* seg, size_t file_idx,
                      uint32_t copies, InflightLimiter* limiter, SendCounters* counters) {
    // The caller owns pipe_read_fd and closes it after this returns.
    auto fail = [&](const std::string& msg) {
        std::lock_guard<std::mutex> lock(cout_mutex);
        std::cerr << "[Pipe " << file_idx << "] " << msg << std::endl;
        return false;
    };

    while (true) {
        uint64_t nbytes = 0;
        if (!readAll(pipe_read_fd, &nbytes, sizeof(nbytes)))
            return fail("Read error on size header");
        if (nbytes == 0) break;  // end-of-stream sentinel

        // Back-pressure: wait for a free in-flight slot before taking the payload off the
        // pipe. While this blocks, the child blocks in write() and stops reading ROOT.
        limiter->acquire();

        auto* buf = new uint8_t[nbytes];
        if (!readAll(pipe_read_fd, buf, nbytes)) {
            delete[] buf;
            limiter->release();
            return fail("Read error on batch data");
        }

        auto* batch = new SharedBatch{buf, nbytes, {copies}, limiter, counters};

        // Queue the same buffer `copies` times. Event number 0 = let the Segmenter assign
        // the next one: E2SAR applies an explicit number with userEventNum.exchange(n)
        // followed by userEventNum++ as two separate steps, so explicit numbers from
        // several reader threads can collide, and the reassembler keys batches on
        // (eventNum, dataId). Each copy also gets its own LB tick and entropy, so the
        // load balancer and the reassembler treat the copies as separate events, and
        // the copies of one batch get consecutive event numbers.
        for (uint32_t c = 0; c < copies; ++c) {
            bool queued = false;
            int  retries = 0;
            std::string error;
            while (!queued && retries < PIPE_MAX_RETRIES) {
                auto res = seg->addToSendQueue(buf, nbytes, 0, 0, 0, &onCopySent, batch);
                if (!res.has_error()) {
                    queued = true;
                } else if (res.error().code() == e2sar::E2SARErrorc::MemoryError) {
                    std::this_thread::sleep_for(std::chrono::microseconds(100));
                    retries++;
                } else {
                    error = "Send error: " + res.error().message();
                    break;
                }
            }
            if (!queued) {
                if (error.empty())
                    error = "Failed to queue batch after " + std::to_string(PIPE_MAX_RETRIES)
                            + " retries";
                // Copies already queued keep their references and free the buffer when
                // they are sent; drop the references of the copies that never made it.
                releaseRefs(batch, copies - c);
                return fail(error);
            }
            counters->copies_queued.fetch_add(1);
        }
    }
    return true;
}

// Prints one goodput line every `interval_s` seconds while sending, then a final line
// when stop() is called (after segmenter->stopThreads(), so every callback has run).
// Goodput counts payload bytes of completed sends only (no LB/RE/UDP/IP headers).
class SendReporter {
public:
    SendReporter(const SendCounters& counters, const InflightLimiter& limiter,
                 const e2sar::Segmenter& seg, double interval_s)
        : counters_(counters), limiter_(limiter), seg_(seg), interval_s_(interval_s),
          start_(std::chrono::steady_clock::now()), last_t_(start_) {
        if (interval_s_ > 0)
            thread_ = std::thread([this] { run(); });
    }
    ~SendReporter() { stop(); }

    void stop() {
        {
            std::lock_guard<std::mutex> lk(m_);
            if (stopped_) return;
            stopped_ = true;
        }
        cv_.notify_all();
        if (thread_.joinable()) thread_.join();
        report(true);
    }

private:
    void run() {
        std::unique_lock<std::mutex> lk(m_);
        const auto period = std::chrono::duration<double>(interval_s_);
        while (!cv_.wait_for(lk, period, [this] { return stopped_; })) {
            lk.unlock();
            report(false);
            lk.lock();
        }
    }

    void report(bool final_line) {
        const auto now     = std::chrono::steady_clock::now();
        const uint64_t cps = counters_.copies_sent.load();
        const uint64_t bs  = counters_.bytes_sent.load();
        const double total_s = std::chrono::duration<double>(now - start_).count();
        const double dt      = std::chrono::duration<double>(now - last_t_).count();
        const double avg_gbps  = total_s > 0 ? bs * 8.0 / total_s / 1e9 : 0.0;
        const double last_gbps = dt > 0 ? (bs - last_bytes_) * 8.0 / dt / 1e9 : 0.0;

        std::ostringstream o;
        o << std::fixed << std::setprecision(1) << "[Send] " << total_s << " s"
          << " | batches sent " << cps << " (+" << (cps - last_copies_) << ")"
          << " | " << bs / (1024.0 * 1024.0) << " MB"
          << std::setprecision(2);
        if (final_line)
            o << " | goodput " << avg_gbps << " Gbps avg (final)";
        else
            o << " | goodput " << last_gbps << " Gbps (last "
              << std::setprecision(1) << dt << " s), "
              << std::setprecision(2) << avg_gbps << " Gbps avg";
        o << " | in flight " << limiter_.current() << "/" << limiter_.limit()
          << " | errors " << seg_.getSendStats().errCnt;
        {
            std::lock_guard<std::mutex> lock(cout_mutex);
            std::cout << o.str() << std::endl;
        }
        last_t_      = now;
        last_bytes_  = bs;
        last_copies_ = cps;
    }

    const SendCounters&    counters_;
    const InflightLimiter& limiter_;
    const e2sar::Segmenter& seg_;
    const double           interval_s_;
    const std::chrono::steady_clock::time_point start_;
    std::chrono::steady_clock::time_point last_t_;
    uint64_t               last_bytes_{0};
    uint64_t               last_copies_{0};
    bool                   stopped_{false};
    std::mutex             m_;
    std::condition_variable cv_;
    std::thread            thread_;
};

// Select E2SAR send-side optimizations. sendmmsg (one syscall per event instead of
// one per frame) is the default; if this E2SAR build lacks it, warn and fall back to
// plain sendmsg rather than failing. Must be called before the Segmenter is created.
void selectSendOptimizations(bool use_sendmmsg) {
    if (!use_sendmmsg) {
        std::cout << "sendmmsg disabled (--no-sendmmsg); using default send path" << std::endl;
        return;
    }
    std::vector<e2sar::Optimizations::Code> opts{e2sar::Optimizations::Code::sendmmsg};
    auto res = e2sar::Optimizations::select(opts);
    if (res.has_error()) {
        std::cerr << "Warning: unable to select sendmmsg optimization ("
                  << res.error().message()
                  << "); continuing without send optimizations" << std::endl;
    }
}

// Select E2SAR receive-side optimizations (--recvmmsg). Unlike sendmmsg this is opt-in, and
// failing to get it is an error: the user asked for it explicitly. Must be called before
// the Reassembler is created.
bool selectRecvOptimizations(bool use_recvmmsg) {
    if (!use_recvmmsg) return true;
    std::vector<e2sar::Optimizations::Code> opts{e2sar::Optimizations::Code::recvmmsg};
    auto res = e2sar::Optimizations::select(opts);
    if (res.has_error()) {
        std::cerr << "Error: unable to select recvmmsg optimization ("
                  << res.error().message() << ")" << std::endl;
        return false;
    }
    return true;
}

static std::string selectedOptimizationsString() {
    auto opts = e2sar::Optimizations::selectedAsStrings();
    if (opts.empty()) return "none";
    std::string out;
    for (size_t i = 0; i < opts.size(); ++i) {
        if (i) out += ",";
        out += opts[i];
    }
    return out;
}

// Size of the Segmenter's send queue (E2SAR's default, set explicitly). With the in-flight
// limit at most max_inflight x repeat copies are queued at once, and parseArgs() keeps
// that product at or below this size so addToSendQueue() never finds the queue full.
static constexpr uint32_t SEND_QUEUE_SIZE = 2047;

// Initialize and start E2SAR Segmenter
std::unique_ptr<e2sar::Segmenter> initializeSegmenter(
    const std::string& uri_str,
    uint16_t data_id,
    uint32_t event_src_id,
    uint16_t mtu,
    bool withCP,
    float rateGbps,
    uint32_t num_send_sockets,
    bool validateCert,
    const std::string& send_ip) {

    std::cout << "\nInitializing E2SAR Segmenter..." << std::endl;

    auto uri_result = e2sar::EjfatURI::getFromString(uri_str,
        e2sar::EjfatURI::TokenType::instance, false);

    if (uri_result.has_error()) {
        std::cerr << "Error parsing URI: " << uri_result.error().message() << std::endl;
        return nullptr;
    }

    e2sar::EjfatURI uri = uri_result.value();

    if (withCP) {
        e2sar::LBManager lbm(uri, validateCert);
        if (send_ip.empty()) {
            std::cout << "Auto-Registering sender with load balancer..." << std::endl;
            auto addres = lbm.addSenderSelf();
            if (addres.has_error()) {
                std::cerr << "Unable to add sender to allow list: " << addres.error().message() << std::endl;
                return nullptr;
            }
        } else {
            std::cout << "Registering sender with ip " << send_ip << " with load balancer..." << std::endl;
            std::vector<std::string> senders;
            senders.push_back(send_ip);
            auto addres = lbm.addSenders(senders);
            if (addres.has_error()) {
                std::cerr << "Unable to add sender to allow list: " << addres.error().message() << std::endl;
                return nullptr;
            }
        }
        std::cout << "  Sender registered successfully" << std::endl;
    }

    e2sar::Segmenter::SegmenterFlags sflags;
    sflags.mtu = mtu;
    sflags.useCP = withCP;
    sflags.numSendSockets = num_send_sockets;
    sflags.rateGbps = rateGbps;
    sflags.eventQueueSize = SEND_QUEUE_SIZE;

    auto segmenter = std::make_unique<e2sar::Segmenter>(uri, data_id, event_src_id, sflags);

    auto open_result = segmenter->openAndStart();
    if (open_result.has_error()) {
        std::cerr << "Error starting segmenter: " << open_result.error().message() << std::endl;
        return nullptr;
    }

    std::cout << "Segmenter started successfully" << std::endl;
    std::cout << "  MTU: " << segmenter->getMTU() << " bytes" << std::endl;
    std::cout << "  Max payload: " << segmenter->getMaxPldLen() << " bytes" << std::endl;
    std::cout << "  Send rate: " << sflags.rateGbps << " Gbps" << std::endl;
    std::cout << "  Send sockets: " << sflags.numSendSockets << std::endl;
    std::cout << "  Optimizations: " << selectedOptimizationsString() << std::endl;

    return segmenter;
}

// Initialize and start E2SAR Reassembler
std::unique_ptr<e2sar::Reassembler> initializeReassembler(
    const std::string& uri_str,
    const std::string& recv_ip,
    uint16_t recv_port,
    size_t num_threads,
    int event_timeout_ms,
    bool withCP,
    bool validateCert,
    size_t rcv_bufsize_mb,
    unsigned int rcv_batch) {

    std::cout << "\nInitializing E2SAR Reassembler..." << std::endl;

    auto uri_result = e2sar::EjfatURI::getFromString(uri_str,
        e2sar::EjfatURI::TokenType::instance, false);

    if (uri_result.has_error()) {
        std::cerr << "Error parsing URI: " << uri_result.error().message() << std::endl;
        return nullptr;
    }

    e2sar::EjfatURI uri = uri_result.value();

    e2sar::Reassembler::ReassemblerFlags rflags;
    rflags.useCP = withCP;
    rflags.eventTimeout_ms = event_timeout_ms;
    rflags.validateCert = validateCert;
    // Per-socket receive buffer. E2SAR's default is 3 MB, which unpaced senders overrun:
    // bursts of 85-90k packets/s filled it every second in the LB sweep (phase 2). The
    // kernel caps SO_RCVBUF at net.core.rmem_max, and E2SAR refuses to open the socket if
    // it gets less than it asked for, so check before registering with the LB.
    rflags.rcvSocketBufSize = static_cast<int>(rcv_bufsize_mb * 1024 * 1024);
    rflags.rcvIovecSize = rcv_batch;

    std::unique_ptr<e2sar::Reassembler> reassembler;
    try {
        if (recv_ip.empty()) {
            std::cout << "No --recv-ip specified, auto-detecting interface..." << std::endl;
            reassembler = std::make_unique<e2sar::Reassembler>(
                uri, recv_port, num_threads, rflags);
        } else {
            boost::asio::ip::address ip;
            try {
                ip = boost::asio::ip::make_address(recv_ip);
            } catch (const std::exception& e) {
                std::cerr << "Error parsing IP address: " << e.what() << std::endl;
                return nullptr;
            }
            reassembler = std::make_unique<e2sar::Reassembler>(
                uri, ip, recv_port, num_threads, rflags);
        }
    } catch (const e2sar::E2SARException& e) {
        std::cerr << "Error initializing Reassembler: " << e.what() << std::endl;
        return nullptr;
    }

    std::cout << "Using IP address: " << reassembler->get_dataIP() << std::endl;
    std::cout << "Receiving on ports: " << reassembler->get_recvPorts().first
              << ":" << reassembler->get_recvPorts().second << std::endl;

    auto hostname_res = e2sar::NetUtil::getHostName();
    if (!hostname_res.has_error()) {
        auto regres = reassembler->registerWorker(hostname_res.value());
        if (regres.has_error()) {
            std::cerr << "Warning: Unable to register worker: "
                      << regres.error().message() << std::endl;
        }
    }

    auto open_result = reassembler->openAndStart();
    if (open_result.has_error()) {
        std::cerr << "Error starting reassembler: " << open_result.error().message() << std::endl;
        return nullptr;
    }

    std::cout << "Reassembler started successfully" << std::endl;
    std::cout << "  Batch reassembly timeout: " << event_timeout_ms << " ms" << std::endl;
    std::cout << "  Socket receive buffer: " << rcv_bufsize_mb << " MB" << std::endl;
    std::cout << "  Optimizations: " << selectedOptimizationsString();
    if (e2sar::Optimizations::isSelected(e2sar::Optimizations::Code::recvmmsg))
        std::cout << " (" << rcv_batch << " packets per call)";
    std::cout << std::endl;
    std::cout << "  Receive threads: " << num_threads << std::endl;

    return reassembler;
}

// Statistics for receiving events
struct ReceiveStats {
    std::atomic<uint64_t> events_received{0};
    std::atomic<uint64_t> events_written{0};
    std::atomic<uint64_t> write_errors{0};
    std::atomic<uint64_t> total_bytes{0};
    std::atomic<uint64_t> data_id_mismatches{0};

    void printProgress() const {
        std::cout << "  Batches received: " << events_received
                  << " | Written: " << events_written
                  << " | Errors: " << write_errors
                  << " | DataID mismatches: " << data_id_mismatches
                  << " | Total MB: " << (total_bytes / (1024.0 * 1024.0))
                  << std::endl;
    }
};

// Receive events and write to memory-mapped files
bool receiveEvents(e2sar::Reassembler& reassembler, const std::string& output_pattern,
                   uint16_t expected_data_id, bool noSave) {
    std::cout << "\nStarting batch reception..." << std::endl;
    std::cout << "Output pattern: " << output_pattern << std::endl;
    std::cout << "Press Ctrl+C to stop\n" << std::endl;

    ReceiveStats stats;
    uint8_t* event_buffer = nullptr;
    size_t event_size;
    e2sar::EventNum_t event_num;
    uint16_t data_id;

    auto start_time   = std::chrono::steady_clock::now();
    auto last_progress = start_time;

    while (keep_receiving) {
        auto result = reassembler.recvEvent(&event_buffer, &event_size,
                                            &event_num, &data_id, 1000);

        auto now = std::chrono::steady_clock::now();
        if (std::chrono::duration_cast<std::chrono::seconds>(now - last_progress).count() >= 5) {
            stats.printProgress();
            last_progress = now;
        }

        if (result.has_error()) continue;
        if (result.value() == -1) continue;

        if (data_id != expected_data_id) {
            stats.data_id_mismatches++;
            std::lock_guard<std::mutex> lock(cout_mutex);
            std::cerr << "Warning: received data_id=" << data_id
                      << " expected=" << expected_data_id
                      << " event_num=" << event_num << std::endl;
            delete[] event_buffer;
            event_buffer = nullptr;
            continue;
        }

        stats.events_received++;
        stats.total_bytes += event_size;

        std::string filename = formatFilename(output_pattern, event_num);

        // sometimes we just want to count events stats
        if (not noSave) {
            if (writeMemoryMappedFile(filename, event_buffer, event_size)) {
                stats.events_written++;
            } else {
                stats.write_errors++;
                std::cerr << "Failed to write event " << event_num << std::endl;
            }
        }

        delete[] event_buffer;
        event_buffer = nullptr;
    }

    auto end_time = std::chrono::steady_clock::now();
    auto duration = std::chrono::duration_cast<std::chrono::milliseconds>(end_time - start_time);

    std::cout << "\n========== Reception Complete ==========" << std::endl;
    std::cout << "Batches received: "       << stats.events_received    << std::endl;
    std::cout << "Batches written: "        << stats.events_written     << std::endl;
    std::cout << "Write errors: "          << stats.write_errors       << std::endl;
    std::cout << "DataID mismatches: "     << stats.data_id_mismatches << std::endl;
    std::cout << "Total data: "            << (stats.total_bytes / (1024.0 * 1024.0)) << " MB" << std::endl;
    std::cout << "Duration: "        << duration.count() << " ms" << std::endl;

    if (stats.events_received > 0) {
        double mbps = (stats.total_bytes * 8.0 / 1000000.0) / (duration.count() / 1000.0);
        std::cout << "Average rate: " << mbps << " Mbps" << std::endl;
    }

    auto reas_stats = reassembler.getStats();
    std::cout << "\nReassembler Statistics:" << std::endl;
    std::cout << "  Total packets: "    << reas_stats.totalPackets    << std::endl;
    std::cout << "  Total bytes: "      << reas_stats.totalBytes      << std::endl;
    std::cout << "  Batch success: "    << reas_stats.eventSuccess    << std::endl;
    std::cout << "  Batch loss: "  << reas_stats.reassemblyLoss  << std::endl;
    std::cout << "  Enqueue loss: "     << reas_stats.enqueueLoss     << std::endl;
    std::cout << "  Data errors: "      << reas_stats.dataErrCnt      << std::endl;
    std::cout << "  gRPC errors: "      << reas_stats.grpcErrCnt      << std::endl;

    std::vector<boost::tuple<e2sar::EventNum_t, u_int16_t, size_t>> lostEvents;
    while (true) {
        auto res = reassembler.get_LostEvent();
        if (res.has_error()) break;
        lostEvents.push_back(res.value());
    }

    std::cout << "\tBatches lost so far (<Evt ID:Data ID/num frags rcvd>): ";
    for (auto evt : lostEvents) {
        std::cout << "<" << evt.get<0>() << ":" << evt.get<1>() << "/" << evt.get<2>() << "> ";
    }
    std::cout << std::endl;

    return stats.write_errors == 0 && stats.data_id_mismatches == 0;
}

// E2SAR Segmenter refuses more than 128 send sockets (e2sarDPSegmenter.hpp).
static constexpr uint32_t MAX_SEND_SOCKETS = 128;

CommandLineArgs parseArgs(int argc, char* argv[]) {
    CommandLineArgs args;

    po::options_description desc("ROOT File Reader - Extract named trees from ROOT files and send/receive via E2SAR");
    desc.add_options()
        ("help,h", "Show this help message")
        ("tree,t", po::value<std::string>(&args.tree_name),
         "Name of the tree to extract (required for sender mode)")
        ("send,s", po::bool_switch(&args.send_data)->default_value(false),
         "Enable E2SAR network sending")
        ("recv,r", po::bool_switch(&args.recv_data)->default_value(false),
         "Enable E2SAR network receiving")
        ("uri,u", po::value<std::string>(&args.ejfat_uri),
         "EJFAT URI for E2SAR (required for --send or --recv)")
        ("dataid", po::value<uint16_t>(&args.data_id)->default_value(0),
         "Data ID for E2SAR (default: 0)")
        ("eventsrcid", po::value<uint32_t>(&args.event_src_id)->default_value(1),
         "Event source ID for E2SAR (default: 1)")
        ("bufsize-mb", po::value<size_t>(&args.bufsize_mb)->default_value(10),
         "Batch size in MB for streaming (default: 10)")
        ("mtu", po::value<uint16_t>(&args.mtu)->default_value(1500),
         "MTU size in bytes for E2SAR segmenter (default: 1500)")
        ("recv-ip", po::value<std::string>(&args.recv_ip),
         "IP address for receiver to listen on (optional; auto-detected if omitted)")
        ("recv-port", po::value<uint16_t>(&args.recv_port)->default_value(19522),
         "Starting UDP port for receiver (default: 19522)")
        ("recv-bufsize-mb", po::value<size_t>(&args.recv_bufsize_mb)->default_value(3),
         "Receiver: socket receive buffer per UDP port in MB (default: 3; must not exceed "
         "net.core.rmem_max)")
        ("recvmmsg", po::bool_switch(&args.use_recvmmsg)->default_value(false),
         "Receiver: use the recvmmsg optimization (many packets per system call)")
        ("recv-batch", po::value<unsigned int>(&args.recv_batch)->default_value(100),
         "Receiver: packets per recvmmsg call (default: 100; with --recvmmsg)")
        ("recv-threads", po::value<size_t>(&args.recv_threads)->default_value(1),
         "Number of receiver threads (default: 1)")
        ("output-pattern,o", po::value<std::string>(&args.output_pattern)->default_value("event_{:08d}.dat"),
         "Output file naming pattern for received events (default: event_{:08d}.dat)")
        ("event-timeout", po::value<int>(&args.event_timeout_ms)->default_value(500),
         "Event reassembly timeout in milliseconds (default: 500)")
        ("files", po::value<std::vector<std::string>>(&args.file_paths),
         "ROOT files to process (required for sender mode)")
        ("toy", po::bool_switch(&args.use_toy)->default_value(false),
         "Use Dalitz toy-MC event schema (dalitz_root_tree branches)")
        ("gluex", po::bool_switch(&args.use_gluex)->default_value(false),
         "Use GlueX kinematic-fit event schema (myTree branches)")
        ("nosave", po::bool_switch(&args.noSaveEvents)->default_value(false),
         "Don't save events that are received into files, just count stats")
        ("withcp,c", po::bool_switch()->default_value(false),
         "enable control plane interactions")
        ("rate", po::value<float>(&args.rateGbps)->default_value(1.0),
         "send rate in Gbps (defaults to 1.0, negative value means no limit)")
        ("numsocks", po::value<uint32_t>(&args.num_send_sockets)->default_value(4),
         "number of send sockets/threads in the Segmenter (default: max(4, P x N) where "
         "P is the number of files read at a time and N the --repeat value; max 128)")
        ("max-inflight", po::value<uint32_t>(&args.max_inflight)->default_value(0),
         "max batches queued for sending and not yet sent; readers wait when it is "
         "reached (default: max(4, 2 x P, 2 x ceil(numsocks / N)), capped so that "
         "max-inflight x N <= 2047)")
        ("report-interval", po::value<double>(&args.report_interval_s)->default_value(5.0),
         "seconds between goodput lines while sending (default: 5; 0 = final line only)")
        ("dry-run", po::bool_switch(&args.dry_run)->default_value(false),
         "print the effective sender settings (files at a time, copies, send sockets, "
         "in-flight limit) and exit without reading or sending")
        ("no-sendmmsg", po::bool_switch()->default_value(false),
         "don't use the sendmmsg send optimization (used by default when available)")
        ("novalidate,v", po::bool_switch()->default_value(false),
         "don't validate server SSL certificate")
        ("dir", po::value<std::string>(&args.dir_path),
         "Directory of *.root files to process (mutually exclusive with positional files)")
        ("parallel", po::value<uint32_t>(&args.parallel_streams)->default_value(4),
         "Number of files read at a time when sending (default: 4, or 1 with --repeat)")
        ("repeat", po::value<uint32_t>(&args.repeat)->default_value(1),
         "Send N copies of the data: each file is read once and every batch is sent N "
         "times through the same Segmenter, so event numbers stay unique under one data "
         "ID (default: 1; requires --send; can be combined with --parallel)")
        ("send-ip", po::value<std::string>(&args.send_ip),
         "IP address for sender to register (optional; auto-detected if omitted)");

    po::positional_options_description pos;
    pos.add("files", -1);

    po::variables_map vm;

    try {
        po::store(po::command_line_parser(argc, argv)
                  .options(desc)
                  .positional(pos)
                  .run(), vm);

        if (vm.count("help")) {
            std::cout << "Usage:\n"
                      << "  Sender (files): " << argv[0] << " --toy|--gluex --tree <tree_name> --send --uri <ejfat_uri> [--parallel P] [--repeat N] [OPTIONS] <file1.root> ...\n"
                      << "  Sender (dir):   " << argv[0] << " --toy|--gluex --tree <tree_name> --send --uri <ejfat_uri> --dir <dir> [--parallel P] [--repeat N] [OPTIONS]\n"
                      << "  Receiver:       " << argv[0] << " --recv --uri <ejfat_uri> [--recv-ip <ip>] [OPTIONS]\n\n"
                      << desc << "\n"
                      << "Examples:\n"
                      << "  Read only (toy):   " << argv[0] << " --toy  --tree dalitz_root_tree data/file.root\n"
                      << "  Read only (dir):   " << argv[0] << " --toy  --tree dalitz_root_tree --dir data/\n"
                      << "  Send (toy):        " << argv[0] << " --toy  -t dalitz_root_tree --send -u ejfat://... --bufsize-mb 5 file.root\n"
                      << "  Send (dir):        " << argv[0] << " --toy  -t dalitz_root_tree --send -u ejfat://... --dir data/ --parallel 8\n"
                      << "  Send 3 copies:     " << argv[0] << " --gluex -t myTree          --send -u ejfat://... --dir data/ --repeat 3\n"
                      << "  3 copies, 2 files at a time: " << argv[0] << " --gluex -t myTree --send -u ejfat://... --dir data/ --repeat 3 --parallel 2\n"
                      << "  Send (gluex):      " << argv[0] << " --gluex -t myTree          --send -u ejfat://... --bufsize-mb 5 file.root\n"
                      << "  Send (jumbo):      " << argv[0] << " --toy  -t dalitz_root_tree --send -u ejfat://... --mtu 9000 file.root\n"
                      << "  Receive:           " << argv[0] << " --recv -u ejfat://... --recv-ip 127.0.0.1 -o output_{:06d}.dat\n";
            std::exit(0);
        }

        po::notify(vm);

        if (args.send_data && args.recv_data)
            throw std::runtime_error("Cannot use --send and --recv simultaneously");

        if (!args.dir_path.empty() && !args.file_paths.empty())
            throw std::runtime_error("--dir and positional files are mutually exclusive");

        if (args.parallel_streams == 0)
            throw std::runtime_error("--parallel must be greater than 0");

        if (args.repeat == 0)
            throw std::runtime_error("--repeat must be greater than 0");

        // --repeat applies only to sending.
        const bool repeat_given   = !vm["repeat"].defaulted();
        const bool parallel_given = !vm["parallel"].defaulted();
        if (repeat_given && args.recv_data)
            throw std::runtime_error("--repeat is not valid with --recv");
        if (repeat_given && !args.send_data)
            throw std::runtime_error("--repeat requires --send");
        if (args.repeat > SEND_QUEUE_SIZE)
            throw std::runtime_error("--repeat must not exceed "
                                     + std::to_string(SEND_QUEUE_SIZE));
        if (!vm["max-inflight"].defaulted() && args.max_inflight == 0)
            throw std::runtime_error("--max-inflight must be greater than 0");
        if (args.report_interval_s < 0)
            throw std::runtime_error("--report-interval must not be negative");
        if (args.dry_run && !args.send_data)
            throw std::runtime_error("--dry-run requires --send");

        if (!args.dir_path.empty()) {
            namespace fs = std::filesystem;
            for (const auto& entry : fs::directory_iterator(args.dir_path))
                if (entry.is_regular_file() && entry.path().extension() == ".root")
                    args.file_paths.push_back(entry.path().string());
            std::sort(args.file_paths.begin(), args.file_paths.end());
            if (args.file_paths.empty())
                throw std::runtime_error("No .root files found in: " + args.dir_path);
            std::cout << "Found " << args.file_paths.size()
                      << " .root file(s) in " << args.dir_path << std::endl;
        }

        // --repeat N: each file is read once and the parent sends every batch N times
        // (parentReaderLoop). Without --parallel, --repeat reads one file at a time
        // (not the --parallel default of 4), so --repeat 1 is a true single-copy
        // baseline and --repeat N keeps one reader core busy.
        if (repeat_given && !parallel_given)
            args.parallel_streams = 1;

        // Files actually read at a time: --parallel, capped by the number of files.
        const uint64_t eff_parallel = args.file_paths.empty()
            ? args.parallel_streams
            : std::min<uint64_t>(args.parallel_streams, args.file_paths.size());

        // Send thread pool size: unless --numsocks is explicit, scale it with the send
        // load, P files at a time x N copies (floor of 4 keeps the old default).
        if (vm["numsocks"].defaulted()) {
            const uint64_t load = eff_parallel * args.repeat;
            args.num_send_sockets = static_cast<uint32_t>(
                std::min<uint64_t>(std::max<uint64_t>(4, load), UINT32_MAX));
        }
        if (args.num_send_sockets == 0)
            throw std::runtime_error("--numsocks must be greater than 0");
        if (args.num_send_sockets > MAX_SEND_SOCKETS) {
            if (!vm["numsocks"].defaulted())
                throw std::runtime_error("--numsocks must not exceed "
                                         + std::to_string(MAX_SEND_SOCKETS));
            std::cerr << "Warning: clamping send sockets from " << args.num_send_sockets
                      << " to the E2SAR limit of " << MAX_SEND_SOCKETS << std::endl;
            args.num_send_sockets = MAX_SEND_SOCKETS;
        }

        // In-flight limit (batches queued to E2SAR and not yet sent): one queued copy
        // plus a spare per send thread, and at least two batches per reader. At most
        // max_inflight x repeat copies sit in the Segmenter's send queue, so keep that
        // within SEND_QUEUE_SIZE.
        const uint32_t inflight_cap = std::max<uint32_t>(1, SEND_QUEUE_SIZE / args.repeat);
        if (vm["max-inflight"].defaulted()) {
            const uint32_t per_sock = 2 * ((args.num_send_sockets + args.repeat - 1) / args.repeat);
            const uint64_t want = std::max<uint64_t>({4, 2 * eff_parallel, per_sock});
            args.max_inflight = static_cast<uint32_t>(std::min<uint64_t>(want, inflight_cap));
        } else if (args.max_inflight > inflight_cap) {
            throw std::runtime_error("--max-inflight x --repeat must not exceed "
                                     + std::to_string(SEND_QUEUE_SIZE)
                                     + " (the E2SAR send queue size); use --max-inflight <= "
                                     + std::to_string(inflight_cap));
        }

        if (!args.recv_data) {
            if (!args.use_toy && !args.use_gluex)
                throw std::runtime_error("One of --toy or --gluex must be specified");
            if (args.use_toy && args.use_gluex)
                throw std::runtime_error("--toy and --gluex are mutually exclusive");
        }

        if (args.send_data) {
            if (args.ejfat_uri.empty())
                throw std::runtime_error("--uri is required when --send is enabled");
            if (args.tree_name.empty())
                throw std::runtime_error("--tree is required when --send is enabled");
            if (args.file_paths.empty())
                throw std::runtime_error("ROOT file(s) required when --send is enabled");
            if (args.bufsize_mb == 0)
                throw std::runtime_error("--bufsize-mb must be greater than 0");
            if (args.mtu < 576 || args.mtu > 9000)
                throw std::runtime_error("--mtu must be between 576 and 9000 bytes");
        }

        if (args.recv_data) {
            if (args.ejfat_uri.empty())
                throw std::runtime_error("--uri is required when --recv is enabled");
            if (args.event_timeout_ms <= 0)
                throw std::runtime_error("--event-timeout must be greater than 0");
            // SO_RCVBUF is an int: keep it well inside that.
            if (args.recv_bufsize_mb == 0 || args.recv_bufsize_mb > 1024)
                throw std::runtime_error("--recv-bufsize-mb must be between 1 and 1024");
            if (args.recv_batch == 0 || args.recv_batch > 1024)
                throw std::runtime_error("--recv-batch must be between 1 and 1024 (IOV_MAX)");
        }
        const bool recv_tuning_given = !vm["recv-bufsize-mb"].defaulted()
            || vm["recvmmsg"].as<bool>() || !vm["recv-batch"].defaulted();
        if (recv_tuning_given && !args.recv_data)
            throw std::runtime_error("--recv-bufsize-mb, --recvmmsg and --recv-batch require --recv");
        if (!vm["recv-batch"].defaulted() && !vm["recvmmsg"].as<bool>())
            throw std::runtime_error("--recv-batch requires --recvmmsg");

        if (!args.send_data && !args.recv_data) {
            if (args.tree_name.empty())
                throw std::runtime_error("--tree is required for read-only mode");
            if (args.file_paths.empty())
                throw std::runtime_error("ROOT file(s) required for read-only mode");
        }

    } catch (const po::error& e) {
        std::cerr << "Error: " << e.what() << "\n\n" << desc << std::endl;
        throw;
    } catch (const std::exception& e) {
        std::cerr << "Error: " << e.what() << "\n\n" << desc << std::endl;
        throw;
    }

    args.withCP   = vm["withcp"].as<bool>();
    args.use_sendmmsg = !vm["no-sendmmsg"].as<bool>();
    args.validate = !vm["novalidate"].as<bool>();

    return args;
}

int main(int argc, char* argv[]) {
    ROOT::EnableThreadSafety();

    try {
        auto args = parseArgs(argc, argv);

        if (args.recv_data) {
            signal(SIGINT, signalHandler);

            // Check the socket buffer against the kernel limit before registering with the
            // LB: E2SAR fails openAndStart() if the kernel caps SO_RCVBUF below the request,
            // and by then the worker is already registered.
            {
                std::ifstream f("/proc/sys/net/core/rmem_max");
                long long rmem_max = 0;
                if (f >> rmem_max) {
                    const long long want = static_cast<long long>(args.recv_bufsize_mb) * 1024 * 1024;
                    if (want > rmem_max) {
                        std::cerr << "Error: --recv-bufsize-mb " << args.recv_bufsize_mb
                                  << " exceeds net.core.rmem_max (" << rmem_max / (1024 * 1024)
                                  << " MB); raise the sysctl or lower the option" << std::endl;
                        return 1;
                    }
                }
            }
            if (!selectRecvOptimizations(args.use_recvmmsg))
                return 1;

            auto reassembler = initializeReassembler(
                args.ejfat_uri, args.recv_ip, args.recv_port,
                args.recv_threads, args.event_timeout_ms,
                args.withCP, args.validate,
                args.recv_bufsize_mb, args.recv_batch);

            if (!reassembler) {
                std::cerr << "Failed to initialize E2SAR reassembler" << std::endl;
                return 1;
            }

            bool success = receiveEvents(*reassembler, args.output_pattern, args.data_id, args.noSaveEvents);

            std::cout << "\nDeregistering worker..." << std::endl;
            auto deregres = reassembler->deregisterWorker();
            if (deregres.has_error()) {
                std::cerr << "Unable to deregister worker on exit: "
                          << deregres.error().message() << std::endl;
            }

            std::cout << "Stopping reassembler..." << std::endl;
            reassembler->stopThreads();

            return success ? 0 : 1;
        }

        // Sender/Read-only mode
        int success_count = 0;
        int failure_count = 0;

        if (args.send_data) {
            const size_t total_files = args.file_paths.size();
            const size_t N = std::min((size_t)args.parallel_streams, total_files);
            std::cout << "\nProcessing " << total_files << " file(s), "
                      << N << " at a time, each batch sent " << args.repeat
                      << " time(s)..." << std::endl;
            std::cout << "In-flight limit: " << args.max_inflight << " batches ("
                      << args.max_inflight * args.bufsize_mb << " MB)" << std::endl;
            if (args.dry_run) {
                std::cout << "Send sockets: " << args.num_send_sockets << std::endl;
                return 0;
            }

            // Declared before the Segmenter so they outlive it: its destructor drains the
            // send queue, and the callbacks of those sends use the counters and limiter.
            SendCounters    counters;
            InflightLimiter limiter(args.max_inflight);

            selectSendOptimizations(args.use_sendmmsg);

            // Create the single shared Segmenter up front.
            // Child processes only read ROOT data and write to pipes — they never
            // call into gRPC/E2SAR, so forking after Segmenter creation is safe.
            auto segmenter = initializeSegmenter(args.ejfat_uri, args.data_id,
                                                 args.event_src_id, args.mtu,
                                                 args.withCP, args.rateGbps,
                                                 args.num_send_sockets,
                                                 args.validate,
                                                 args.send_ip);
            if (!segmenter) {
                std::cerr << "Failed to initialize E2SAR segmenter" << std::endl;
                return 1;
            }
            std::cout << "Segmenter ready. Max payload: "
                      << segmenter->getMaxPldLen() << " bytes" << std::endl;

            auto send_start_ = boost::chrono::high_resolution_clock::now();
            SendReporter reporter(counters, limiter, *segmenter, args.report_interval_s);

            // Work queue: keep up to N files in flight and start the next file as soon as
            // any reader finishes. (The old scheme ran rounds of N and waited for the whole
            // round, so every round lasted as long as its largest file; with corpus files
            // differing up to 4x in size, about half the readers sat idle. LB sweep phase 3.)
            //
            // Each file gets a child process (ROOT reading) writing to a pipe, and a parent
            // thread (parentReaderLoop) queuing its batches to the Segmenter. The thread
            // posts its file index to `done` when its pipe hits end-of-stream or fails; the
            // main thread then reaps that child and launches the next file. At most N pipes
            // and N children exist at any time, so FDs and PIDs never accumulate.
            struct Slot {
                pid_t             pid;
                std::future<bool> reader;
            };
            // Read ends of pipes the parent still holds (one per active file). A new child
            // closes them all so it doesn't keep other files' pipes open. Guarded by
            // open_fds_mtx because reader threads close and remove their own fd.
            std::set<int>           open_read_fds;
            std::mutex              open_fds_mtx;
            std::map<size_t, Slot>  active;      // file index -> running child + thread
            std::mutex              done_mtx;
            std::condition_variable done_cv;
            std::deque<size_t>      done;        // file indices whose reader thread returned

            auto launch = [&](size_t i) -> bool {
                int fds[2];
                int prc;
                {
                    std::lock_guard<std::mutex> fds_lock(open_fds_mtx);
                    prc = pipe(fds);
                }
                if (prc < 0) {
                    std::cerr << "pipe() failed: " << strerror(errno) << std::endl;
                    return false;
                }

                // Hold cout_mutex across fork(). The goodput reporter thread takes it to
                // print; if it held it at the moment of fork(), the child would inherit a
                // locked mutex (with no thread left to unlock it) and hang on its first
                // thread_print(). Holding it here gives the child an unlocked copy, since
                // the lock_guard unlocks it in both processes.
                // open_fds_mtx is held too, so a reader thread can't be halfway through
                // updating open_read_fds when the child copies it.
                pid_t pid;
                {
                    std::lock_guard<std::mutex> fds_lock(open_fds_mtx);
                    std::lock_guard<std::mutex> fork_lock(cout_mutex);
                    pid = fork();
                }
                if (pid < 0) {
                    std::cerr << "fork() failed: " << strerror(errno) << std::endl;
                    close(fds[0]); close(fds[1]);
                    return false;
                }

                if (pid == 0) {
                    // child: close the other files' pipe read ends (inherited) and its own
                    // read end. The parent never holds other pipes' write ends. No lock
                    // here: only this thread exists in the child, and fork() happened
                    // under open_fds_mtx (above), so the set is consistent.
                    for (int rfd : open_read_fds) close(rfd);
                    close(fds[0]);
                    std::unique_ptr<RootFileProcessor> proc;
                    if (args.use_toy)
                        proc = std::make_unique<ToyFileProcessor>(args, nullptr, i, fds[1]);
                    else
                        proc = std::make_unique<GluexFileProcessor>(args, nullptr, i, fds[1]);

                    bool ok = proc->process(args.file_paths[i], args.tree_name);
                    close(fds[1]);
                    _exit(ok ? 0 : 1);
                }

                // parent: discard the write end immediately; the reader thread owns (and
                // closes) the read end.
                close(fds[1]);
                {
                    std::lock_guard<std::mutex> lock(cout_mutex);
                    std::cout << "  Process " << i << " (pid " << pid << "): "
                              << args.file_paths[i] << std::endl;
                }
                const int rfd = fds[0];
                {
                    std::lock_guard<std::mutex> fds_lock(open_fds_mtx);
                    open_read_fds.insert(rfd);
                }
                Slot slot{pid, std::async(std::launch::async, [&, rfd, i]() {
                    bool ok = parentReaderLoop(rfd, segmenter.get(), i, args.repeat,
                                               &limiter, &counters);
                    // Remove and close under open_fds_mtx, which fork() also holds: a child
                    // then never sees a closed fd number in the set (pipe() could already
                    // have reused it for the new child's own write end), and pipe() can't
                    // hand out a number that is still in the set.
                    {
                        std::lock_guard<std::mutex> fds_lock(open_fds_mtx);
                        open_read_fds.erase(rfd);
                        close(rfd);
                    }
                    {
                        std::lock_guard<std::mutex> lk(done_mtx);
                        done.push_back(i);
                    }
                    done_cv.notify_one();
                    return ok;
                })};
                active.emplace(i, std::move(slot));
                return true;
            };

            auto finish = [&](size_t i) {
                auto it = active.find(i);
                if (it == active.end()) return;
                if (it->second.reader.get()) success_count++;
                else {
                    failure_count++;
                    std::cerr << "Reader thread " << i << " failed" << std::endl;
                }
                int status = 0;
                waitpid(it->second.pid, &status, 0);
                if (!WIFEXITED(status) || WEXITSTATUS(status) != 0)
                    std::cerr << "Child process " << i << " (pid " << it->second.pid
                              << ") reported failure" << std::endl;
                active.erase(it);
            };

            size_t next = 0;
            bool launch_failed = false;
            while (next < total_files || !active.empty()) {
                // Fill free slots.
                while (!launch_failed && next < total_files && active.size() < N) {
                    if (!launch(next)) { launch_failed = true; break; }
                    ++next;
                }
                if (active.empty()) break;   // only after a launch failure
                // Wait for any reader to finish, then reap it.
                size_t finished;
                {
                    std::unique_lock<std::mutex> lk(done_mtx);
                    done_cv.wait(lk, [&] { return !done.empty(); });
                    finished = done.front();
                    done.pop_front();
                }
                finish(finished);
            }
            if (launch_failed) {
                failure_count += static_cast<int>(total_files - next);
                std::cerr << "Could not start " << (total_files - next)
                          << " file(s) (pipe/fork failure); they were not sent" << std::endl;
            }

            // Blocks until the send queue is drained and every send callback has run.
            segmenter->stopThreads();

            auto send_end_ = boost::chrono::high_resolution_clock::now();
            auto elapsed_usec_ = boost::chrono::duration_cast<boost::chrono::microseconds>(
                                     send_end_ - send_start_);
            reporter.stop();

            const uint64_t queued     = counters.copies_queued.load();
            const uint64_t sent       = counters.copies_sent.load();
            const uint64_t bytes_sent = counters.bytes_sent.load();
            auto send_stats = segmenter->getSendStats();
            std::cout << "\n========== E2SAR Final Statistics ==========" << std::endl;
            std::cout << "Total UDP packets sent: " << send_stats.msgCnt << std::endl;
            std::cout << "Send errors: "               << send_stats.errCnt << std::endl;
            std::cout << "Total batches submitted: "   << queued << std::endl;
            std::cout << "Total batches sent: "        << sent << std::endl;
            std::cout << "Total payload sent (MB): "   << bytes_sent / (1024.0 * 1024.0) << std::endl;
            std::cout << "Goodput (Gbps): "
                      << bytes_sent * 8.0 / (elapsed_usec_.count() * 1000.0) << std::endl;
            std::cout << "Estimated effective throughput (Gbps): "
                      << (static_cast<double>(send_stats.msgCnt) * segmenter->getMaxPldLen() * 8.0)
                         / (elapsed_usec_.count() * 1000.0) << std::endl;
            if (sent != queued)
                std::cerr << "WARNING: " << queued << " batches submitted but " << sent
                          << " sent" << std::endl;
            if (send_stats.errCnt > 0) {
                std::cerr << "WARNING: Errors occurred during sending (last errno "
                          << send_stats.lastErrno << ": " << strerror(send_stats.lastErrno)
                          << "; last E2SAR error: "
                          << make_error_code(send_stats.lastE2SARError).message() << ")"
                          << std::endl;
            }

        } else {
            // Read-only: process files sequentially (no network, no parallelism needed)
            std::cout << "\nProcessing " << args.file_paths.size()
                      << " file(s) (read-only)..." << std::endl;
            for (size_t i = 0; i < args.file_paths.size(); ++i) {
                std::cout << "  File " << i << ": " << args.file_paths[i] << std::endl;
                std::unique_ptr<RootFileProcessor> proc;
                if (args.use_toy)
                    proc = std::make_unique<ToyFileProcessor>(args, nullptr, i);
                else
                    proc = std::make_unique<GluexFileProcessor>(args, nullptr, i);
                bool result = proc->process(args.file_paths[i], args.tree_name);
                if (result) success_count++;
                else {
                    failure_count++;
                    std::cerr << "File " << i << " failed" << std::endl;
                }
            }
        }

        std::cout << "\nProcessing complete: "
                  << success_count << " file(s) processed successfully";
        if (failure_count > 0)
            std::cout << ", " << failure_count << " file(s) failed";
        std::cout << std::endl;

        return failure_count > 0 ? 1 : 0;

    } catch (const std::exception& e) {
        std::cerr << "Error: " << e.what() << std::endl;
        return 1;
    }
}
