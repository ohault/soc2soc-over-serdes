// SPDX-License-Identifier: BSD-2-Clause
// Dual-clock packet ring with commit and abort.
//
// The write side stores words at a speculative pointer as they arrive and
// makes a packet visible only by committing it: the commit pushes a
// descriptor through an asynchronous FIFO, and the read side reads exactly
// the words a descriptor it has taken covers. Words of a packet that is
// aborted (or never committed) are overwritten by the next packet and are
// never addressable from the read side. RING_WORDS and DESC_FIFO_DEPTH must
// be powers of two >= 4.
//
// Write side (wr_clk):
//   wr_en      stores wr_data at the speculative pointer. A word that cannot
//              be stored (ring full, packet already overflowed, write side
//              still held in reset) sets wr_overflowed instead.
//   wr_abort   discards every word written since the last commit and clears
//              wr_overflowed. It overrides wr_en and wr_commit in the same
//              cycle: that word is not stored and nothing is committed.
//   wr_commit  commits the words written in EARLIER cycles and pushes
//              wr_desc. A wr_en in the same cycle is the first word of the
//              next packet. wr_commit while wr_commit_ready is low commits
//              nothing and acts as wr_abort, so a refused packet never
//              leaves words behind.
//   wr_commit_ready  high when the packet written so far is complete in the
//              ring, the descriptor FIFO has room and both sides have left
//              reset.
//   So every wr_en since the last commit or abort is either stored or blocks
//   the commit. The ring does not interpret wr_desc: the writer must make it
//   describe exactly the words it wrote for that packet.
//
// Read side (rd_clk):
//   desc_valid/desc_ready/desc_data  first-word-fall-through descriptors.
//   rd_en      reads the next word in commit order; rd_data holds it from
//              the next cycle until the cycle after the next rd_en. There is
//              no empty flag: the reader must issue exactly as many rd_en as
//              the descriptors it has taken cover, and none before.
//
// Space is returned word by word: the read address crosses to wr_clk as a
// Gray code that steps by at most one per rd_clk cycle. The write side sees
// it late, which only over-reports the fill level, so an unread word is
// never overwritten and the ring holds exactly RING_WORDS words.
//
// Reset contract: wr_rst_n and rd_rst_n must be the same asynchronous
// signal. Assertion is asynchronous and clears both sides at once; release
// is synchronised in each domain, the ring first and the descriptor FIFO
// two cycles later. No descriptor is pushed before both sides of the FIFO
// have left reset: wr_commit_ready rises at the second wr_clk edge after
// the fourth rd_clk edge after release, and not before the fourth wr_clk
// edge. The reader must be reset with the ring: descriptors taken before a
// reset are void. wr_en must be low on the first wr_clk edge after release,
// which any writer reset by the same signal guarantees.
module bonded_packet_ring #(
    parameter integer DATA_WIDTH = 32,
    parameter integer RING_WORDS = 8192,
    parameter integer DESC_WIDTH = 45,
    parameter integer DESC_FIFO_DEPTH = 16,
    parameter integer ADDR_WIDTH = $clog2(RING_WORDS)
) (
    input  wire                  wr_clk,
    input  wire                  wr_rst_n,
    input  wire                  wr_en,
    input  wire [DATA_WIDTH-1:0] wr_data,
    input  wire                  wr_abort,
    input  wire                  wr_commit,
    input  wire [DESC_WIDTH-1:0] wr_desc,
    output wire                  wr_commit_ready,
    output reg                   wr_overflowed,

    input  wire                  rd_clk,
    input  wire                  rd_rst_n,
    input  wire                  rd_en,
    output wire [DATA_WIDTH-1:0] rd_data,
    output wire                  desc_valid,
    input  wire                  desc_ready,
    output wire [DESC_WIDTH-1:0] desc_data
);
    localparam integer PTR_WIDTH = ADDR_WIDTH + 1;

    initial begin
        if (RING_WORDS < 4 || (RING_WORDS & (RING_WORDS-1)) != 0)
            $error("RING_WORDS must be a power of two and at least four");
        if ((1 << ADDR_WIDTH) != RING_WORDS)
            $error("ADDR_WIDTH must be log2(RING_WORDS)");
    end

    (* async_reg = "true" *) reg [1:0] wr_reset_sync;
    (* async_reg = "true" *) reg [1:0] rd_reset_sync;
    wire wr_local_rst_n = wr_reset_sync[1];
    wire rd_local_rst_n = rd_reset_sync[1];

    always @(posedge wr_clk or negedge wr_rst_n) begin
        if (!wr_rst_n) wr_reset_sync <= 2'b00;
        else wr_reset_sync <= {wr_reset_sync[0], 1'b1};
    end

    always @(posedge rd_clk or negedge rd_rst_n) begin
        if (!rd_rst_n) rd_reset_sync <= 2'b00;
        else rd_reset_sync <= {rd_reset_sync[0], 1'b1};
    end

    // Write pointers count words modulo 2*RING_WORDS, like rd_ptr, so that
    // their difference distinguishes an empty ring from a full one.
    reg [PTR_WIDTH-1:0] wr_spec_ptr;
    reg [PTR_WIDTH-1:0] wr_commit_ptr;
    reg                 full_q;

    reg [PTR_WIDTH-1:0] rd_ptr;
    reg [PTR_WIDTH-1:0] rd_gray;
    (* async_reg = "true" *) reg [PTR_WIDTH-1:0] rd_gray_sync1, rd_gray_sync2;
    reg [PTR_WIDTH-1:0] rd_bin_q;

    // The descriptor FIFO requires traffic to wait until both of its sides
    // have left reset. rd_fifo_release repeats the two-stage release the
    // FIFO applies to rd_local_rst_n; its level crosses to wr_clk.
    reg [1:0] rd_fifo_release;
    (* async_reg = "true" *) reg [1:0] rd_up_sync;

    always @(posedge rd_clk or negedge rd_local_rst_n) begin
        if (!rd_local_rst_n) rd_fifo_release <= 2'b00;
        else rd_fifo_release <= {rd_fifo_release[0], 1'b1};
    end

    always @(posedge wr_clk or negedge wr_local_rst_n) begin
        if (!wr_local_rst_n) rd_up_sync <= 2'b00;
        else rd_up_sync <= {rd_up_sync[0], rd_fifo_release[1]};
    end

    // desc_wr_ready is low while the write side of the FIFO, and so of the
    // ring, is in reset.
    wire desc_wr_ready;
    assign wr_commit_ready = !wr_overflowed && desc_wr_ready && rd_up_sync[1];

    wire do_abort  = wr_abort || (wr_commit && !wr_commit_ready);
    wire do_commit = wr_commit && wr_commit_ready && !wr_abort;
    wire do_write  = wr_en && wr_local_rst_n && !do_abort &&
                     !full_q && !wr_overflowed;

    // Gray to binary: bit i is the parity of the Gray bits at and above i.
    wire [PTR_WIDTH-1:0] rd_bin_sync;
    genvar bit_index;
    generate
        for (bit_index = 0; bit_index < PTR_WIDTH; bit_index = bit_index + 1) begin : gray_to_bin
            assign rd_bin_sync[bit_index] = ^(rd_gray_sync2 >> bit_index);
        end
    endgenerate

    wire [PTR_WIDTH-1:0] wr_spec_next =
        do_abort ? wr_commit_ptr
                 : wr_spec_ptr + {{(PTR_WIDTH-1){1'b0}}, do_write};
    // rd_bin_q is an old value of rd_ptr, never a future one, so used_next
    // is at least the true fill level and at most RING_WORDS.
    wire [PTR_WIDTH-1:0] used_next = wr_spec_next - rd_bin_q;

    always @(posedge wr_clk or negedge wr_local_rst_n) begin
        if (!wr_local_rst_n) begin
            wr_spec_ptr <= {PTR_WIDTH{1'b0}};
            wr_commit_ptr <= {PTR_WIDTH{1'b0}};
            rd_gray_sync1 <= {PTR_WIDTH{1'b0}};
            rd_gray_sync2 <= {PTR_WIDTH{1'b0}};
            rd_bin_q <= {PTR_WIDTH{1'b0}};
            full_q <= 1'b0;
        end else begin
            rd_gray_sync1 <= rd_gray;
            rd_gray_sync2 <= rd_gray_sync1;
            rd_bin_q <= rd_bin_sync;
            wr_spec_ptr <= wr_spec_next;
            if (do_commit)
                wr_commit_ptr <= wr_spec_ptr;
            // Registered so that the RAM write enable does not depend on a
            // subtraction. It uses the previous rd_bin_q, which again only
            // over-reports the fill level.
            full_q <= used_next[ADDR_WIDTH];
        end
    end

    // Cleared by the raw reset, not the synchronised one: a word offered
    // while the pointers are still held in reset is lost, and must block the
    // commit of its packet like a word that met a full ring.
    always @(posedge wr_clk or negedge wr_rst_n) begin
        if (!wr_rst_n)
            wr_overflowed <= 1'b0;
        else if (do_abort)
            wr_overflowed <= 1'b0;
        else if (wr_en && (full_q || !wr_local_rst_n))
            wr_overflowed <= 1'b1;
    end

    // rd_ptr moves by 0 or 1 per cycle, so rd_gray changes one bit at a
    // time and any sample of the bus in wr_clk decodes to a value rd_ptr
    // really had.
    wire [PTR_WIDTH-1:0] rd_ptr_next = rd_ptr + {{(PTR_WIDTH-1){1'b0}}, rd_en};

    always @(posedge rd_clk or negedge rd_local_rst_n) begin
        if (!rd_local_rst_n) begin
            rd_ptr <= {PTR_WIDTH{1'b0}};
            rd_gray <= {PTR_WIDTH{1'b0}};
        end else begin
            rd_ptr <= rd_ptr_next;
            rd_gray <= (rd_ptr_next >> 1) ^ rd_ptr_next;
        end
    end

    bonded_dc_ram #(
        .DATA_WIDTH(DATA_WIDTH),
        .DEPTH(RING_WORDS),
        .ADDR_WIDTH(ADDR_WIDTH)
    ) ring_ram (
        .wr_clk(wr_clk),
        .wr_en(do_write),
        .wr_addr(wr_spec_ptr[ADDR_WIDTH-1:0]),
        .wr_data(wr_data),
        .rd_clk(rd_clk),
        .rd_en(rd_en && rd_local_rst_n),
        .rd_addr(rd_ptr[ADDR_WIDTH-1:0]),
        .rd_data(rd_data)
    );

    // The FIFO is reset by the ring's synchronised resets: both still assert
    // asynchronously and together, and each FIFO side leaves reset after the
    // ring side that feeds it.
    bonded_async_fifo #(
        .DATA_WIDTH(DESC_WIDTH),
        .DEPTH(DESC_FIFO_DEPTH)
    ) desc_fifo (
        .wr_clk(wr_clk),
        .wr_rst_n(wr_local_rst_n),
        .wr_valid(do_commit),
        .wr_ready(desc_wr_ready),
        .wr_data(wr_desc),
        .rd_clk(rd_clk),
        .rd_rst_n(rd_local_rst_n),
        .rd_valid(desc_valid),
        .rd_ready(desc_ready),
        .rd_data(desc_data)
    );
endmodule
