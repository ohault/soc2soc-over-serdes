// SPDX-License-Identifier: BSD-2-Clause
// Packet ring test: commit, abort, abort racing a write, wrap, exact-fit
// fill, descriptor FIFO refusal, read backpressure and asynchronous reset in
// the middle of a packet, on unrelated clocks with ppm offsets.
//
// Each case below runs the same directed and random sequence with its own
// clock pair. Time is in femtoseconds (one delay unit), so that a ppm
// offset of a 4 ns half period is an integer.
//
// Checks: every committed word reads back once, in order; no word of an
// aborted or refused packet is ever read; rd_gray changes at most one bit
// per rd_clk cycle; the write side never holds more than RING_WORDS unread
// words and never reports overflow while an old read pointer still left
// room; rd_data holds between reads; no address is read within two rd_clk
// cycles of its write, or written within two wr_clk cycles of its read.
//
// NEG selects a deliberate fault that the bench must report (0 = none):
//   1  rd_gray carries the binary read pointer
//   2  the ring never sees wr_abort during the random traffic
//   3  the full flag is stuck low
//   4  one bit of one stored word is flipped
//   5  only the write side is reset in the middle of the run
//   6  the full flag is stuck low during the random traffic only
//   7  the write side does not wait for the read side to leave reset
module tb_bonded_packet_ring_case #(
    parameter integer CASE_ID = 0,
    parameter integer RING_WORDS = 64,
    parameter integer WR_HALF = 4000000,
    parameter integer RD_HALF = 5000000,
    parameter integer PACKETS = 3000,
    parameter integer SEED = 0,
    parameter integer MAX_IDS = 1 << 19,
    parameter integer NEG = 0
) (
    output reg done
);
    localparam integer A = $clog2(RING_WORDS);
    localparam integer P = A + 1;
    localparam integer DESC_WIDTH = 45;
    localparam integer DESC_DEPTH = 16;
    localparam integer MAX_DESC = 1 << 16;
    // Upper bound, in wr_clk cycles, of the age of the read pointer the
    // write side decides with (two synchroniser stages, binary register,
    // registered full flag, plus alignment).
    localparam integer LAG = 8;
    localparam [31:0] ID_MUL = 32'h9E3779B1;
    localparam [31:0] ID_INV = 32'h0E8B2F51;

    reg wr_clk = 1'b0;
    reg rd_clk = 1'b0;
    always #(WR_HALF) wr_clk = ~wr_clk;
    initial begin
        #(RD_HALF / 3 + 137);
        forever #(RD_HALF) rd_clk = ~rd_clk;
    end

    reg rst_n = 1'b0;
    reg por_done = 1'b0;
    reg neg_armed = 1'b0;

    reg         wr_en = 1'b0;
    reg         wr_abort = 1'b0;
    reg         wr_commit = 1'b0;
    reg  [31:0] wr_data = 32'd0;
    reg  [DESC_WIDTH-1:0] wr_desc = {DESC_WIDTH{1'b0}};
    wire        wr_commit_ready;
    wire        wr_overflowed;

    reg         rd_en = 1'b0;
    reg         desc_ready = 1'b0;
    wire [31:0] rd_data;
    wire        desc_valid;
    wire [DESC_WIDTH-1:0] desc_data;

    wire        dut_wr_abort = (NEG == 2 && neg_armed) ? 1'b0 : wr_abort;
    wire [31:0] dut_wr_data =
        (NEG == 4 && wr_data == (32'd40 * ID_MUL)) ? (wr_data ^ 32'h0000_0080) : wr_data;
    wire        dut_rd_rst_n = (NEG == 5) ? (rst_n || por_done) : rst_n;

    bonded_packet_ring #(
        .DATA_WIDTH(32),
        .RING_WORDS(RING_WORDS),
        .DESC_WIDTH(DESC_WIDTH),
        .DESC_FIFO_DEPTH(DESC_DEPTH)
    ) dut (
        .wr_clk(wr_clk), .wr_rst_n(rst_n),
        .wr_en(wr_en), .wr_data(dut_wr_data),
        .wr_abort(dut_wr_abort), .wr_commit(wr_commit), .wr_desc(wr_desc),
        .wr_commit_ready(wr_commit_ready), .wr_overflowed(wr_overflowed),
        .rd_clk(rd_clk), .rd_rst_n(dut_rd_rst_n),
        .rd_en(rd_en), .rd_data(rd_data),
        .desc_valid(desc_valid), .desc_ready(desc_ready), .desc_data(desc_data)
    );

    initial begin
        if (NEG == 1) force dut.rd_gray = dut.rd_ptr;
        if (NEG == 3) force dut.full_q = 1'b0;
        if (NEG == 6) begin
            wait (neg_armed);
            force dut.full_q = 1'b0;
        end
        if (NEG == 7) force dut.rd_up_sync = 2'b11;
    end

    // ------------------------------------------------------------------
    // Reference model. It follows the port contract only: a packet exists
    // when wr_commit meets wr_commit_ready without wr_abort, and then holds
    // every word offered since the previous commit or abort.
    // ------------------------------------------------------------------
    localparam [1:0] ID_FREE = 2'd0, ID_COMMITTED = 2'd1, ID_DEAD = 2'd2, ID_READ = 2'd3;

    reg [1:0]  id_state [0:MAX_IDS-1];
    reg [31:0] exp_word [0:MAX_IDS-1];
    reg [DESC_WIDTH-1:0] exp_desc [0:MAX_DESC-1];
    reg [63:0] exp_desc_time [0:MAX_DESC-1];
    reg [31:0] tmp_word [0:4*RING_WORDS-1];
    integer tmp_n = 0;
    integer exp_wr = 0, exp_rd = 0;
    integer dsc_wr = 0, dsc_rd = 0;
    integer next_id = 0;

    integer n_commit = 0, n_abort = 0, n_refused = 0, n_overflow = 0;
    integer n_reset = 0, n_wrap = 0, n_words_read = 0, n_desc_read = 0;
    integer n_race = 0, n_stalled_reads = 0, n_release_overflow = 0;
    integer max_staleness = 0;

    // Last access time of every ring address, for the collision check.
    reg [63:0] wr_time [0:RING_WORDS-1];
    reg [63:0] rd_time [0:RING_WORDS-1];
    reg        wr_time_valid [0:RING_WORDS-1];
    reg        rd_time_valid [0:RING_WORDS-1];
    reg [63:0] min_read_after_write = 64'hffff_ffff_ffff_ffff;
    reg [63:0] min_write_after_read = 64'hffff_ffff_ffff_ffff;
    reg [A-1:0] wr_addr_now, rd_addr_now;
    integer init_i;

    initial begin
        for (init_i = 0; init_i < MAX_IDS; init_i = init_i + 1)
            id_state[init_i] = ID_FREE;
        for (init_i = 0; init_i < RING_WORDS; init_i = init_i + 1) begin
            wr_time_valid[init_i] = 1'b0;
            rd_time_valid[init_i] = 1'b0;
        end
        if (ID_MUL * ID_INV != 32'd1) begin
            $display("ERROR: bench constants: ID_INV is not the inverse of ID_MUL");
            $fatal(1);
        end
    end

    task fail;
        input [8*96-1:0] message;
        begin
            $display("ERROR: case %0d at %0t fs: %0s", CASE_ID, $time, message);
            $fatal(1);
        end
    endtask

    task kill_tmp;
        integer k;
        begin
            for (k = 0; k < tmp_n; k = k + 1)
                id_state[tmp_word[k] * ID_INV] = ID_DEAD;
            tmp_n = 0;
        end
    endtask

    task model_offer_word;
        begin
            if (tmp_n >= 4*RING_WORDS) fail("bench: packet longer than the model buffer");
            tmp_word[tmp_n] = wr_data;
            tmp_n = tmp_n + 1;
        end
    endtask

    integer mon_k;
    always @(posedge wr_clk) begin
        if (rst_n) begin
            if (wr_commit_ready === 1'bx || wr_overflowed === 1'bx)
                fail("write-side status is X");
            // Reset contract of the descriptor FIFO: no traffic before both
            // of its sides have left reset.
            if (dut.do_commit && !(dut.desc_fifo.wr_local_rst_n && dut.desc_fifo.rd_local_rst_n))
                fail("descriptor pushed while a side of the descriptor FIFO is in reset");
            if (dut.do_write) begin
                wr_addr_now = dut.wr_spec_ptr[A-1:0];
                if (rd_time_valid[wr_addr_now]) begin
                    if ($time - rd_time[wr_addr_now] < min_write_after_read)
                        min_write_after_read = $time - rd_time[wr_addr_now];
                    if ($time - rd_time[wr_addr_now] < 4 * WR_HALF)
                        fail("address written within two wr_clk cycles of its read");
                end
                wr_time[wr_addr_now] = $time;
                wr_time_valid[wr_addr_now] = 1'b1;
            end
            if (wr_abort || (wr_commit && !wr_commit_ready)) begin
                // The word offered in the cycle of an abort dies with the packet.
                if (wr_en) begin
                    model_offer_word;
                    n_race = n_race + 1;
                end
                kill_tmp;
                if (wr_abort) n_abort = n_abort + 1;
                else n_refused = n_refused + 1;
            end else begin
                if (wr_commit) begin
                    if (wr_desc[15:0] != tmp_n) fail("bench: descriptor length differs from the words offered");
                    if (dsc_wr >= MAX_DESC) fail("bench: too many descriptors");
                    for (mon_k = 0; mon_k < tmp_n; mon_k = mon_k + 1) begin
                        exp_word[exp_wr] = tmp_word[mon_k];
                        id_state[tmp_word[mon_k] * ID_INV] = ID_COMMITTED;
                        exp_wr = exp_wr + 1;
                    end
                    exp_desc[dsc_wr] = wr_desc;
                    exp_desc_time[dsc_wr] = $time;
                    dsc_wr = dsc_wr + 1;
                    tmp_n = 0;
                    n_commit = n_commit + 1;
                end
                if (wr_en) model_offer_word;
            end
        end
    end

    // A reset voids everything written and not yet read.
    integer flush_k;
    always @(negedge rst_n) begin
        kill_tmp;
        for (flush_k = exp_rd; flush_k < exp_wr; flush_k = flush_k + 1)
            id_state[exp_word[flush_k] * ID_INV] = ID_DEAD;
        exp_rd = exp_wr;
        dsc_rd = dsc_wr;
        n_reset = n_reset + 1;
        for (flush_k = 0; flush_k < RING_WORDS; flush_k = flush_k + 1) begin
            wr_time_valid[flush_k] = 1'b0;
            rd_time_valid[flush_k] = 1'b0;
        end
    end

    // ------------------------------------------------------------------
    // Reader: takes one descriptor, then reads the words it covers. It
    // starts reading in the cycle after the descriptor handshake, which is
    // the earliest the contract allows.
    // ------------------------------------------------------------------
    reg [1:0] rd_mode = 2'd1;   // 0 paused, 1 every cycle, 2 half, 3 one in eight
    integer rd_seed;
    integer r_left = 0;
    reg     rd_check = 1'b0;
    reg [31:0] rd_prev = 32'd0;
    reg     rd_prev_valid = 1'b0;
    integer rd_count = 0;
    integer lat_seen = -1;
    reg [63:0] min_desc_latency = 64'hffff_ffff_ffff_ffff;
    integer rd_draw;
    reg     rd_go, rd_en_next;
    integer rd_id;

    always @(posedge rd_clk or negedge rst_n) begin
        if (!rst_n) begin
            rd_en <= 1'b0;
            desc_ready <= 1'b0;
            r_left = 0;
            rd_check = 1'b0;
            rd_prev_valid = 1'b0;
            rd_count = 0;
            lat_seen = -1;
        end else begin
            // Data of the read issued at the previous edge.
            if (rd_check) begin
                if (exp_rd >= exp_wr) fail("word read beyond the committed packets");
                rd_id = rd_data * ID_INV;
                if (rd_id >= 0 && rd_id < next_id && id_state[rd_id] == ID_DEAD)
                    fail("aborted word became readable");
                if (rd_data !== exp_word[exp_rd]) begin
                    $display("ERROR: case %0d at %0t fs: data mismatch at word %0d expected=%h got=%h",
                             CASE_ID, $time, exp_rd, exp_word[exp_rd], rd_data);
                    $fatal(1);
                end
                if (id_state[rd_id] != ID_COMMITTED) fail("word read twice or never committed");
                id_state[rd_id] = ID_READ;
                exp_rd = exp_rd + 1;
                n_words_read = n_words_read + 1;
            end else if (rd_prev_valid && rd_data !== rd_prev) begin
                fail("rd_data changed without rd_en");
            end
            if (rd_check) rd_prev_valid = 1'b1;
            rd_prev = rd_data;

            // Handshakes of this edge.
            if (desc_valid === 1'bx) fail("desc_valid is X");
            if (desc_valid && lat_seen != dsc_rd) begin
                lat_seen = dsc_rd;
                if (dsc_rd < dsc_wr && ($time - exp_desc_time[dsc_rd]) < min_desc_latency)
                    min_desc_latency = $time - exp_desc_time[dsc_rd];
            end
            rd_check = rd_en;
            if (rd_en) begin
                rd_addr_now = dut.rd_ptr[A-1:0];
                if (!wr_time_valid[rd_addr_now]) fail("address read before any write since reset");
                if ($time - wr_time[rd_addr_now] < min_read_after_write)
                    min_read_after_write = $time - wr_time[rd_addr_now];
                if ($time - wr_time[rd_addr_now] < 4 * RD_HALF)
                    fail("address read within two rd_clk cycles of its write");
                rd_time[rd_addr_now] = $time;
                rd_time_valid[rd_addr_now] = 1'b1;
                rd_count = rd_count + 1;
                if (dut.rd_ptr == {P{1'b1}}) n_wrap = n_wrap + 1;
            end
            if (desc_valid && desc_ready) begin
                if (dsc_rd >= dsc_wr) fail("descriptor without a committed packet");
                if (desc_data !== exp_desc[dsc_rd]) begin
                    $display("ERROR: case %0d at %0t fs: descriptor %0d expected=%h got=%h",
                             CASE_ID, $time, dsc_rd, exp_desc[dsc_rd], desc_data);
                    $fatal(1);
                end
                if (r_left != 0) fail("bench: descriptor taken while a packet is being read");
                r_left = desc_data[15:0];
                dsc_rd = dsc_rd + 1;
                n_desc_read = n_desc_read + 1;
            end

            // Requests of the next cycle.
            rd_draw = $random(rd_seed);
            case (rd_mode)
                2'd0: rd_go = 1'b0;
                2'd1: rd_go = 1'b1;
                2'd2: rd_go = rd_draw[4];
                default: rd_go = (rd_draw[6:4] == 3'd0);
            endcase
            rd_en_next = (r_left > 0) && rd_go;
            if (r_left > 0 && !rd_go) n_stalled_reads = n_stalled_reads + 1;
            if (rd_en_next) r_left = r_left - 1;
            rd_en <= rd_en_next;
            desc_ready <= (r_left == 0) && rd_go;
        end
    end

    // ------------------------------------------------------------------
    // Pointer checks.
    // ------------------------------------------------------------------
    function integer ones;
        input [P-1:0] value;
        integer k;
        begin
            ones = 0;
            for (k = 0; k < P; k = k + 1)
                if (value[k]) ones = ones + 1;
        end
    endfunction

    reg [P-1:0] gray_prev = {P{1'b0}};
    reg         gray_prev_valid = 1'b0;
    always @(negedge rst_n) gray_prev_valid = 1'b0;
    always @(posedge rd_clk) begin
        if (!rst_n) begin
            gray_prev_valid = 1'b0;
        end else begin
            if (gray_prev_valid && ones(dut.rd_gray ^ gray_prev) > 1) begin
                $display("ERROR: case %0d at %0t fs: rd_gray changed %0d bits in one rd_clk cycle (%b -> %b)",
                         CASE_ID, $time, ones(dut.rd_gray ^ gray_prev), gray_prev, dut.rd_gray);
                $fatal(1);
            end
            gray_prev = dut.rd_gray;
            gray_prev_valid = 1'b1;
        end
    end

    reg [P-1:0] rd_hist [0:LAG];
    reg [P-1:0] occupancy, stale_occupancy, pointer_lag;
    reg         ovf_prev = 1'b0;
    integer     since_release = 0;
    integer     hist_k;
    always @(posedge wr_clk) begin
        if (!rst_n) begin
            ovf_prev = 1'b0;
            since_release = 0;
            for (hist_k = 0; hist_k <= LAG; hist_k = hist_k + 1)
                rd_hist[hist_k] = {P{1'b0}};
        end else begin
            since_release = since_release + 1;
            occupancy = dut.wr_spec_ptr - rd_count[P-1:0];
            if (occupancy > RING_WORDS) fail("ring holds more than RING_WORDS unread words");
            pointer_lag = rd_count[P-1:0] - dut.rd_bin_q;
            if (pointer_lag > LAG) fail("synchronised read pointer is ahead of or too far behind the reader");
            if (wr_overflowed && !ovf_prev) begin
                n_overflow = n_overflow + 1;
                // Words offered during the reset release window overflow by design.
                if (since_release <= 3) begin
                    n_release_overflow = n_release_overflow + 1;
                end else begin
                    stale_occupancy = dut.wr_spec_ptr - rd_hist[LAG];
                    if (stale_occupancy < RING_WORDS)
                        fail("overflow reported while the ring had room");
                    // Age of the newest read pointer that explains the overflow.
                    hist_k = 0;
                    stale_occupancy = dut.wr_spec_ptr - rd_hist[0];
                    while (stale_occupancy < RING_WORDS) begin
                        hist_k = hist_k + 1;
                        stale_occupancy = dut.wr_spec_ptr - rd_hist[hist_k];
                    end
                    if (hist_k > max_staleness) max_staleness = hist_k;
                end
            end
            ovf_prev = wr_overflowed;
            for (hist_k = LAG; hist_k > 0; hist_k = hist_k - 1)
                rd_hist[hist_k] = rd_hist[hist_k-1];
            rd_hist[0] = rd_count[P-1:0];
        end
    end

    // ------------------------------------------------------------------
    // Writer and test sequence. Stimulus changes one unit after the wr_clk
    // edge, so every monitor above samples what the ring samples.
    // ------------------------------------------------------------------
    integer wr_seed;
    integer w_len = 0;
    reg [31:0] w_seq = 32'd0;
    reg cycle_ready;

    task tick;
        begin
            @(posedge wr_clk);
            #1;
        end
    endtask

    function integer draw;
        input integer range;
        reg [31:0] value;
        begin
            value = $random(wr_seed);
            draw = value % range;
        end
    endfunction

    // One wr_clk cycle with the given strobes.
    task cycle;
        input w;
        input ab;
        input cm;
        begin
            wr_en = w;
            wr_abort = ab;
            wr_commit = cm;
            if (w) begin
                if (next_id >= MAX_IDS) fail("bench: out of word identifiers");
                wr_data = next_id * ID_MUL;
                next_id = next_id + 1;
            end
            if (cm) wr_desc = {w_seq[28:0], w_len[15:0]};
            cycle_ready = wr_commit_ready;
            tick;
            if (ab || (cm && !cycle_ready)) begin
                w_len = 0;
            end else begin
                if (cm) begin
                    w_len = 0;
                    w_seq = w_seq + 32'd1;
                end
                if (w) w_len = w_len + 1;
            end
            wr_en = 1'b0;
            wr_abort = 1'b0;
            wr_commit = 1'b0;
        end
    endtask

    task idle;
        input integer count;
        integer k;
        begin
            for (k = 0; k < count; k = k + 1) cycle(1'b0, 1'b0, 1'b0);
        end
    endtask

    task words;
        input integer count;
        integer k;
        begin
            for (k = 0; k < count; k = k + 1) cycle(1'b1, 1'b0, 1'b0);
        end
    endtask

    task commit_expect_ok;
        begin
            if (!wr_commit_ready) fail("wr_commit_ready low for a packet that fits");
            cycle(1'b0, 1'b0, 1'b1);
        end
    endtask

    task wait_drained;
        integer guard;
        begin
            guard = 0;
            while (!(exp_rd == exp_wr && dsc_rd == dsc_wr && !rd_check && r_left == 0 && !rd_en)) begin
                tick;
                guard = guard + 1;
                if (guard > 200000) fail("timeout waiting for the reader to drain the ring");
            end
        end
    endtask

    // Pause the reader between packets and let the read pointer reach the
    // write side, so that the ring is seen empty.
    task pause_reader_when_empty;
        begin
            rd_mode = 2'd1;
            wait_drained;
            rd_mode = 2'd0;
            idle(LAG + 4);
            if (desc_valid || rd_en) fail("bench: reader not idle after drain");
        end
    endtask

    task async_reset;
        input integer offset;
        input integer hold;
        begin
            wr_en = 1'b0;
            wr_abort = 1'b0;
            wr_commit = 1'b0;
            #(offset);
            rst_n = 1'b0;
            w_len = 0;
            #(hold);
            if (wr_commit_ready !== 1'b0 || wr_overflowed !== 1'b0 || desc_valid !== 1'b0)
                fail("outputs not idle while reset is asserted");
            rst_n = 1'b1;
            por_done = 1'b1;
            release_time = $time;
            release_edges = 0;
        end
    endtask

    // wr_commit_ready needs both sides out of reset: at least four wr_clk
    // edges, at most four rd_clk edges followed by three wr_clk edges.
    reg [63:0] release_time = 64'd0;
    integer release_edges = 0;
    always @(posedge wr_clk) begin
        if (rst_n) begin
            if (wr_commit_ready && release_edges < 4)
                fail("wr_commit_ready high before the write side left reset");
            release_edges = release_edges + 1;
        end
    end

    task wait_commit_ready;
        begin
            while (!wr_commit_ready) begin
                tick;
                if ($time - release_time > 8 * RD_HALF + 8 * WR_HALF)
                    fail("wr_commit_ready did not rise after reset");
            end
        end
    endtask

    reg [P-1:0] spec_before, spec_moved;
    integer accepted, packet, length, gap_mode, word_index, choice, abort_at;
    reg aborted;
    integer directed_resets;

    initial begin
        done = 1'b0;
        wr_seed = 32'h1ace_b00c + CASE_ID * 7919 + SEED * 65537;
        rd_seed = 32'hc001_d00d + CASE_ID * 104729 + SEED * 257;

        // --- Reset release ---------------------------------------------
        async_reset(3 * WR_HALF + 4321, 9 * WR_HALF + 1777);
        wait_commit_ready;
        commit_expect_ok;                 // empty packet as soon as allowed
        idle(2);

        // --- Commit ----------------------------------------------------
        rd_mode = 2'd1;
        words(5);
        idle(5);
        commit_expect_ok;
        wait_drained;
        if (n_words_read != 5 || n_desc_read != 2) fail("first packet not read back");

        // --- Abort, then a packet at the same addresses ------------------
        spec_before = dut.wr_spec_ptr;
        words(3);
        cycle(1'b0, 1'b1, 1'b0);
        if (dut.wr_spec_ptr !== spec_before) fail("abort did not rewind the speculative pointer");
        words(4);
        idle(3);
        commit_expect_ok;
        wait_drained;

        // --- Abort racing a write: the word of that cycle is not stored --
        words(2);
        cycle(1'b1, 1'b1, 1'b0);
        spec_moved = dut.wr_spec_ptr - spec_before;
        if (spec_moved !== 4) fail("write in the cycle of an abort was stored");
        words(3);
        commit_expect_ok;
        wait_drained;

        // --- Commit with a write in the same cycle: next packet's word ---
        words(2);
        idle(1);
        cycle(1'b1, 1'b0, 1'b1);
        words(2);
        commit_expect_ok;
        wait_drained;

        // ... and that word is discarded by an abort of the next packet.
        words(2);
        cycle(1'b1, 1'b0, 1'b1);
        words(1);
        cycle(1'b0, 1'b1, 1'b0);
        words(3);
        commit_expect_ok;
        wait_drained;

        // --- Abort and commit together: abort wins ------------------------
        accepted = n_commit;
        words(2);
        cycle(1'b0, 1'b1, 1'b1);
        if (n_commit != accepted) fail("bench: model committed an aborted packet");
        cycle(1'b0, 1'b1, 1'b0);          // abort with nothing to discard
        words(1);
        commit_expect_ok;
        commit_expect_ok;                 // empty packet: descriptor only
        wait_drained;
        if (n_desc_read != 10) fail("unexpected number of descriptors after the directed cases");

        // --- Exact fit, four packets --------------------------------------
        pause_reader_when_empty;
        spec_before = dut.wr_spec_ptr;
        repeat (4) begin
            words(RING_WORDS / 4);
            if (wr_overflowed) fail("overflow before the ring is full");
            idle(2);
            commit_expect_ok;
        end
        spec_moved = dut.wr_spec_ptr - spec_before;
        if (spec_moved !== RING_WORDS) fail("exact fit did not store RING_WORDS words");
        spec_before = dut.wr_spec_ptr;
        cycle(1'b1, 1'b0, 1'b0);
        if (!wr_overflowed) fail("write into a full ring did not set wr_overflowed");
        if (wr_commit_ready) fail("wr_commit_ready high after an overflow");
        cycle(1'b1, 1'b0, 1'b0);
        if (dut.wr_spec_ptr !== spec_before) fail("write into a full ring moved the pointer");
        cycle(1'b0, 1'b0, 1'b1);          // refused commit acts as abort
        if (wr_overflowed) fail("refused commit did not clear wr_overflowed");
        cycle(1'b1, 1'b0, 1'b0);
        if (!wr_overflowed) fail("second write into a full ring did not set wr_overflowed");
        cycle(1'b0, 1'b1, 1'b0);
        if (wr_overflowed) fail("abort did not clear wr_overflowed");
        if (dut.wr_spec_ptr !== spec_before) fail("overflow handling moved the pointer");
        rd_mode = 2'd2;
        wait_drained;                     // all RING_WORDS words are intact

        // --- Exact fit, one speculative packet ----------------------------
        pause_reader_when_empty;
        words(RING_WORDS);
        if (wr_overflowed) fail("space was not returned: overflow before RING_WORDS words");
        cycle(1'b1, 1'b0, 1'b0);
        if (!wr_overflowed) fail("write past a full speculative packet did not set wr_overflowed");
        cycle(1'b0, 1'b1, 1'b0);
        words(RING_WORDS);
        commit_expect_ok;
        rd_mode = 2'd3;
        idle(40);
        rd_mode = 2'd1;
        wait_drained;

        // --- Descriptor FIFO refusal --------------------------------------
        pause_reader_when_empty;
        accepted = 0;
        while (wr_commit_ready && accepted < 4 * DESC_DEPTH) begin
            words(1);
            if (wr_commit_ready) begin
                cycle(1'b0, 1'b0, 1'b1);
                accepted = accepted + 1;
            end else begin
                cycle(1'b0, 1'b1, 1'b0);
            end
        end
        if (accepted != DESC_DEPTH) fail("descriptor FIFO did not accept exactly its depth");
        words(2);
        spec_before = dut.wr_commit_ptr;
        cycle(1'b0, 1'b0, 1'b1);          // refused: no room for the descriptor
        if (dut.wr_spec_ptr !== spec_before) fail("refused commit left words in the ring");
        rd_mode = 2'd1;
        wait_drained;

        // --- Reset in the middle of a packet -------------------------------
        for (directed_resets = 0; directed_resets < 3; directed_resets = directed_resets + 1) begin
            rd_mode = 2'd3;
            repeat (3) begin
                words(RING_WORDS / 4);
                commit_expect_ok;
            end
            words(2);
            accepted = 0;
            while (!(r_left > 0 && r_left < RING_WORDS / 4)) begin
                tick;
                accepted = accepted + 1;
                if (accepted > 2000) fail("bench: reader never got into a packet");
            end
            async_reset(WR_HALF / 3 + 77 + 1000 * directed_resets,
                        7 * WR_HALF + 311 + 500000 * directed_resets);
            // A word offered on the second edge after release cannot be
            // stored: it must block the commit of its packet.
            tick;
            cycle(1'b1, 1'b0, 1'b0);
            if (!wr_overflowed) fail("word lost during reset release did not set wr_overflowed");
            cycle(1'b0, 1'b0, 1'b1);
            if (wr_overflowed) fail("refused commit after reset did not clear wr_overflowed");
            rd_mode = 2'd0;
            wait_commit_ready;
            idle(12);
            if (desc_valid) fail("descriptor present after reset");
            rd_mode = 2'd1;
            async_reset(draw(2 * WR_HALF) + 1, 5 * WR_HALF + draw(2 * WR_HALF));
            wait_commit_ready;
            commit_expect_ok;             // empty packet as soon as allowed
            words(7);
            commit_expect_ok;
            words(2);
            commit_expect_ok;
            wait_drained;
        end

        // --- Random traffic -------------------------------------------------
        neg_armed = 1'b1;
        for (packet = 0; packet < PACKETS; packet = packet + 1) begin
            case ((packet / 96) % 4)
                0: rd_mode = 2'd1;
                1: rd_mode = 2'd2;
                2: rd_mode = 2'd3;
                default: rd_mode = 2'd1;
            endcase
            choice = draw(100);
            if (choice < 5) length = 0;
            else if (choice < 55) length = 1 + draw(8);
            else if (choice < 90) length = 1 + draw(RING_WORDS / 2);
            else length = RING_WORDS / 2 + draw(RING_WORDS / 2 + 1);
            gap_mode = draw(3);
            // One packet in eight is aborted at a random word, half of them
            // with a word offered in the cycle of the abort.
            abort_at = (draw(8) == 0) ? draw(length + 1) : -1;
            aborted = 1'b0;
            for (word_index = 0; word_index < length && !aborted; word_index = word_index + 1) begin
                if (gap_mode == 1) idle(3);
                else if (gap_mode == 2) idle(draw(3));
                if (word_index == abort_at) begin
                    cycle(draw(2) == 0, 1'b1, 1'b0);
                    aborted = 1'b1;
                end else begin
                    cycle(1'b1, 1'b0, 1'b0);
                end
            end
            if (!aborted) begin
                idle(draw(7));
                choice = draw(100);
                if (!wr_commit_ready) begin
                    if (choice < 50) cycle(1'b0, 1'b1, 1'b0);
                    else cycle(1'b0, 1'b0, 1'b1);
                end else if (choice < 80) cycle(1'b0, 1'b0, 1'b1);
                else if (choice < 88) cycle(1'b0, 1'b1, 1'b0);
                else if (choice < 94) cycle(1'b1, 1'b0, 1'b1);
                else if (choice < 97) cycle(1'b0, 1'b1, 1'b1);
                else cycle(1'b1, 1'b1, 1'b0);
            end
            if (draw(400) == 0) begin
                async_reset(draw(2 * WR_HALF) + 1, 3 * WR_HALF + draw(20 * WR_HALF));
                if (draw(2) == 0) tick;
            end
        end
        cycle(1'b0, 1'b1, 1'b0);

        rd_mode = 2'd1;
        wait_drained;
        idle(LAG + 4);
        if (desc_valid) fail("descriptor left after the final drain");
        if (dut.wr_spec_ptr !== dut.wr_commit_ptr) fail("speculative words left after the final abort");
        if (dut.wr_spec_ptr !== dut.rd_bin_q || dut.full_q) fail("ring not empty after the final drain");
        if (wr_overflowed || !wr_commit_ready) fail("write side not idle after the final drain");

        // The run must have exercised what it claims to check.
        if (n_commit < PACKETS / 8) fail("coverage: too few committed packets");
        if (n_abort < 20 || n_race < 5) fail("coverage: too few aborts");
        if (n_overflow < 20) fail("coverage: too few overflows");
        if (n_refused < 10) fail("coverage: too few refused commits");
        if (n_wrap < 8) fail("coverage: read pointer wrapped too rarely");
        if (n_reset < 5) fail("coverage: too few resets");
        if (n_stalled_reads < 100) fail("coverage: too little read backpressure");
        if (min_desc_latency < 4 * RD_HALF) fail("descriptor visible less than two rd_clk cycles after its commit");

        $display("case %0d ok: ring=%0d wr_half=%0d fs rd_half=%0d fs commits=%0d aborts=%0d (racing a write: %0d) refused=%0d overflows=%0d (in reset release: %0d) resets=%0d words_read=%0d descriptors=%0d rd_wraps=%0d stalled_reads=%0d",
                 CASE_ID, RING_WORDS, WR_HALF, RD_HALF, n_commit, n_abort, n_race, n_refused,
                 n_overflow, n_release_overflow, n_reset, n_words_read, n_desc_read, n_wrap,
                 n_stalled_reads);
        $display("case %0d timing: descriptor visible %0d.%02d rd cycles after commit at least; read %0d.%02d rd cycles after write at least; write %0d.%02d wr cycles after read at least; read pointer at most %0d wr cycles old at an overflow",
                 CASE_ID,
                 min_desc_latency / (2 * RD_HALF), (min_desc_latency * 100 / (2 * RD_HALF)) % 100,
                 min_read_after_write / (2 * RD_HALF), (min_read_after_write * 100 / (2 * RD_HALF)) % 100,
                 min_write_after_read / (2 * WR_HALF), (min_write_after_read * 100 / (2 * WR_HALF)) % 100,
                 max_staleness);
        done = 1'b1;
    end
endmodule

module tb_bonded_packet_ring;
    parameter integer NEG = 0;
    parameter integer PACKETS = 3000;
    parameter integer SEED = 0;

    wire [3:0] done;

    // 125 MHz + 200 ppm into 100 MHz - 200 ppm.
    tb_bonded_packet_ring_case #(
        .CASE_ID(0), .RING_WORDS(64), .WR_HALF(3999200), .RD_HALF(5001000),
        .PACKETS(PACKETS), .SEED(SEED), .NEG(NEG)
    ) fast_writer (.done(done[0]));

    // 125 MHz - 200 ppm into 100 MHz + 200 ppm.
    tb_bonded_packet_ring_case #(
        .CASE_ID(1), .RING_WORDS(64), .WR_HALF(4000800), .RD_HALF(4999000),
        .PACKETS(PACKETS), .SEED(SEED), .NEG(NEG)
    ) slow_writer (.done(done[1]));

    // Reader clock faster than the writer clock, small ring.
    tb_bonded_packet_ring_case #(
        .CASE_ID(2), .RING_WORDS(16), .WR_HALF(4999500), .RD_HALF(4000400),
        .PACKETS(PACKETS), .SEED(SEED), .NEG(NEG)
    ) fast_reader (.done(done[2]));

    // Nearly equal clocks: the phase slides through every alignment.
    tb_bonded_packet_ring_case #(
        .CASE_ID(3), .RING_WORDS(32), .WR_HALF(4000400), .RD_HALF(3999600),
        .PACKETS(PACKETS), .SEED(SEED), .NEG(NEG)
    ) sliding_phase (.done(done[3]));

    initial begin
        wait (&done);
        $display("PASS: packet ring commit, abort, wrap, exact fit, descriptor refusal, backpressure and mid-packet reset on 4 clock pairs");
        $finish;
    end

    initial begin
        #(64'd400_000_000_000_000);
        $display("ERROR: global timeout, done=%b", done);
        $fatal(1);
    end
endmodule
