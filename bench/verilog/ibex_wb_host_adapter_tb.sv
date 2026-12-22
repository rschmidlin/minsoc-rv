// SPDX-License-Identifier: Apache-2.0
//
// Self-checking testbench for ibex_wb_host_adapter.
// Covers all nine corner cases from ibex_wb_host_adapter_testbench_architecture.md,
// plus the bus-error (wb_err) scenarios E1-E3.
//
// Usage:
//   fusesoc run --target sim ::ibex_wb_adapter:0.1
//   fusesoc run --target sim ::ibex_wb_adapter:0.1 --vcd=wave.vcd

`timescale 1ns/1ps

module ibex_wb_host_adapter_tb;

  vlog_tb_utils vlog_tb_utils0 ();

  // WB FSM state encodings from ibex_wb_host_adapter.v.
  localparam [3:0] DUT_CLASSICQ = 4'b0101;
  localparam [3:0] DUT_BURST    = 4'b0110;
  localparam [3:0] DUT_FINISH   = 4'b0111;

  // ---------------------------------------------------------------------------
  // Clock and reset
  // ---------------------------------------------------------------------------
  reg clk = 1'b0;
  reg rst = 1'b1;

  always #5 clk = ~clk;

  // ---------------------------------------------------------------------------
  // DUT connections
  // ---------------------------------------------------------------------------
  reg         req_valid;
  reg  [31:0] req_addr;
  reg         req_we;
  reg  [31:0] req_wdata;
  reg  [3:0]  req_be;
  wire        gnt;

  wire        resp_valid;
  wire [31:0] resp_rdata;
  wire        resp_err;

  wire        wb_cyc;
  wire        wb_stb;
  wire        wb_we;
  wire [31:0] wb_adr;
  wire [31:0] wb_dat_w;
  reg  [31:0] wb_dat_r;
  reg         wb_ack;
  reg         wb_err = 1'b0;
  wire [3:0]  wb_sel;
  wire [2:0]  wb_cti;
  wire [1:0]  wb_bte;

  ibex_wb_host_adapter dut (
    .clk      (clk),
    .rst      (rst),
    .req_valid(req_valid),
    .req_addr (req_addr),
    .req_we   (req_we),
    .req_wdata(req_wdata),
    .req_be   (req_be),
    .gnt      (gnt),
    .resp_valid(resp_valid),
    .resp_rdata(resp_rdata),
    .resp_err (resp_err),
    .wb_cyc   (wb_cyc),
    .wb_stb   (wb_stb),
    .wb_we    (wb_we),
    .wb_adr   (wb_adr),
    .wb_dat_w (wb_dat_w),
    .wb_ack   (wb_ack),
    .wb_err   (wb_err),
    .wb_dat_r (wb_dat_r),
    .wb_sel   (wb_sel),
    .wb_cti   (wb_cti),
    .wb_bte   (wb_bte)
  );

  // ---------------------------------------------------------------------------
  // Memory model helper
  // ---------------------------------------------------------------------------
  function [31:0] mem_data_for_addr(input [31:0] addr);
    mem_data_for_addr = addr ^ 32'h5a5a_1234;
  endfunction

  // ---------------------------------------------------------------------------
  // Scoreboard
  // ---------------------------------------------------------------------------
  reg [31:0] sb_addr  [0:255];
  reg        sb_we    [0:255];
  reg [3:0]  sb_be    [0:255];
  reg [31:0] sb_wdata [0:255];
  integer    sb_wr;
  integer    sb_rd;
  integer    grants_seen;
  integer    responses_seen;
  integer    errors;
  integer    test_no;
  reg [1023:0] testcase_filter;

  // Per-beat Wishbone metadata check (C14/C15) and classic preload-pop
  // invariant (C13).  Both are scoped to the scenarios that need them so the
  // existing C1-C12 behaviour is untouched; reset_dut clears them.
  integer    beat_idx;            // index of granted request the next WB beat serves
  reg        check_beats;         // gate per-beat wb_we/wb_sel/wb_dat_w check
  reg        check_classic_pop;   // gate "no preload-buffer pop on classic ACK" check

  // resp_err as delivered for each response, indexed in grant order.  The
  // E-series tests assert on this instead of sampling resp_err live, because
  // resp_err is a one-cycle pulse that rides along with its resp_valid.
  reg        sb_resp_err [0:255];

  // Capture WB write-side signals for write-request checks.
  reg [31:0] cap_wb_dat_w;
  reg [3:0]  cap_wb_sel;
  reg        cap_wb_we;

  always @(posedge clk) begin
    if (wb_cyc && wb_stb) begin
      cap_wb_dat_w <= wb_dat_w;
      cap_wb_sel   <= wb_sel;
      cap_wb_we    <= wb_we;
    end
  end

  // R10: burst-abort protocol assertion.
  // CYC must not deassert directly from a burst beat (CTI=010).
  // The required sequence is: CTI=010 → CYC=1/STB=0/CTI=111 → CYC=0.
  //
  // ERR is the one exception.  In Wishbone B4 ERR_I is a cycle-terminating
  // signal in its own right: the slave has ended the cycle, the remaining beats
  // of the burst can never be delivered, and the master's correct response is
  // to negate CYC/STB immediately.  Requiring a graceful-abort cycle there
  // would mean issuing one more STB phase to a slave that just refused the
  // transfer, so a CYC drop that answers an ERR is exempt (E2).
  reg        wb_cyc_r;
  reg [2:0]  wb_cti_r;
  reg        wb_err_r;

  always @(posedge clk) begin
    if (rst) begin
      wb_cyc_r <= 1'b0;
      wb_cti_r <= 3'b000;
      wb_err_r <= 1'b0;
    end else begin
      if (wb_cyc_r && !wb_cyc && wb_cti_r == 3'b010 && !wb_err_r)
        fail("R10: burst aborted without CYC=1/STB=0/CTI=111 graceful-abort cycle");
      wb_cyc_r <= wb_cyc;
      wb_cti_r <= wb_cti;
      wb_err_r <= wb_err;
    end
  end

  // C13: while the WB FSM is in CLASSICQ it services a single, non-burst
  // transfer.  In the preload-buffer architecture the transfer's own request
  // was already popped from the buffer back in PREPARE1, so a *parked*
  // sequential next request now sits in slot0.  The classic ACK must therefore
  // NOT pop the preload buffer (preload_buffer_pop) — doing so would swallow
  // that parked request.  (Note this is distinct from fifo_rd_en, the preload
  // buffer's own FIFO-read enable, which legitimately runs during CLASSICQ to
  // keep the slot pipeline filled.)  Scoped via check_classic_pop.
  always @(posedge clk) begin
    if (!rst && check_classic_pop &&
        dut.wb_state == DUT_CLASSICQ && wb_ack && dut.preload_buffer_pop)
      fail("preload buffer popped on classic ACK (parked sequential request swallowed)");
  end

  // L1: fifo_fwft full-flag set-latency monitor.
  // The base FIFO's full_o is a combinational function of the registered
  // read/write pointers, so it should appear on the clock edge *after* the
  // write that fills it (1-cycle latency).  This monitor records, each time
  // fifo_full transitions 0->1, whether the most recent filling write was on
  // the immediately preceding posedge (latency 1) or earlier (latency 2).
  reg     full_q;
  reg     fifo_wr_en_q;
  integer fifo_full_set_latency;

  always @(posedge clk) begin
    if (rst) begin
      full_q                <= 1'b0;
      fifo_wr_en_q          <= 1'b0;
      fifo_full_set_latency <= -1;
    end else begin
      if (!full_q && dut.fifo_full)
        fifo_full_set_latency <= fifo_wr_en_q ? 1 : 2;
      full_q       <= dut.fifo_full;
      fifo_wr_en_q <= dut.fifo_wr_en;
    end
  end

  // ---------------------------------------------------------------------------
  // Wishbone address trace (E-series)
  //
  // wb_cyc_addr[] records the address each Wishbone cycle STARTS with, so a
  // test can prove that a request terminated by ERR is retired rather than
  // replayed as the first transfer of the next cycle.  watch_addr_beats counts
  // every terminated (ACKed or ERRed) beat at watch_addr, which catches a
  // replay anywhere, including one folded into a later burst.
  //
  // Sampling note: both the slave's ACK/ERR and the DUT's wb_adr increment are
  // registered, so at the posedge where the DUT samples wb_ack/wb_err, wb_adr
  // is the address of the beat being terminated.  That is the edge used here.
  reg [31:0] wb_cyc_addr [0:31];
  integer    wb_cyc_count;
  reg        wb_stb_r;
  reg [31:0] watch_addr;
  integer    watch_addr_beats;

  // Where the last ERR landed: its bus address, the CTI it was driven under
  // (000 classic, 010 burst beat, 111 end-of-burst/FINISH beat) and the DUT
  // state that consumed it.  E1/E2/E3 assert on these so each test proves the
  // error really occurred in the phase it claims to cover.
  reg [31:0] err_beat_addr;
  reg [2:0]  err_beat_cti;
  reg [3:0]  err_beat_state;
  integer    err_beats_seen;

  // Preload-buffer context at the moment the error is taken (E5).  The request
  // the errored beat is serving is retired by a pop that was scheduled by the
  // PREVIOUS beat's ACK and lands on this very edge -- the error path never
  // issues one of its own.  Capturing the pop and the fifo_forward condition
  // lets E5 assert it actually exercised that path instead of a quieter one.
  reg        err_beat_pop;         // preload_buffer_pop in flight at the error
  reg        err_beat_fwd;         // fifo_forward: pop + FIFO read on the same edge
  reg        err_beat_fifo_empty;
  reg [31:0] err_beat_slot0;

  // Back pressure actually observed: cycles in which a request was offered and
  // refused because the FIFO was full.
  integer    gnt_blocked_cycles;

  always @(posedge clk) begin
    if (!rst && req_valid && !gnt) gnt_blocked_cycles = gnt_blocked_cycles + 1;
  end

  always @(posedge clk) begin
    if (rst) begin
      wb_stb_r <= 1'b0;
    end else begin
      if (wb_cyc && wb_stb && !wb_stb_r) begin
        if (wb_cyc_count < 32) wb_cyc_addr[wb_cyc_count] = wb_adr;
        wb_cyc_count = wb_cyc_count + 1;
      end
      if (wb_cyc && wb_stb && (wb_ack || wb_err) && (wb_adr === watch_addr))
        watch_addr_beats = watch_addr_beats + 1;
      if (wb_cyc && wb_stb && wb_err) begin
        err_beat_addr       = wb_adr;
        err_beat_cti        = wb_cti;
        err_beat_state      = dut.wb_state;
        err_beat_pop        = dut.preload_buffer_pop;
        err_beat_fwd        = dut.fifo_forward;
        err_beat_fifo_empty = dut.fifo_empty;
        err_beat_slot0      = dut.slot0_addr;
        err_beats_seen      = err_beats_seen + 1;
      end
      wb_stb_r <= wb_cyc && wb_stb;
    end
  end

  // S1: slave-model protocol assertion.
  //
  // Wishbone B4 allows exactly one cycle-terminating signal per bus phase, and
  // ERR ends the cycle outright.  Two things must therefore never be observed:
  //
  //   - wb_ack and wb_err asserted together, and
  //   - any further response after an ERR, until the master negates CYC.
  //
  // The second is easy to get wrong in a registered slave model.  The adapter
  // has registered outputs, so it cannot drop CYC/STB in the same cycle it
  // observes the response -- STB is still high while the adapter is consuming
  // the ERR.  A slave that keys only off STB answers that very same bus phase a
  // second time, with an ACK, immediately after having failed it.
  //
  // This guards the model, not the DUT: the adapter is in IDLE by then and
  // ignores the stray ACK.  It is asserted anyway so the slave cannot silently
  // drift away from the protocol the DUT is being tested against.
  reg err_terminated_cyc;

  always @(posedge clk) begin
    if (rst) begin
      err_terminated_cyc <= 1'b0;
    end else begin
      if (wb_ack && wb_err)
        fail("S1: slave drove wb_ack and wb_err in the same cycle");
      if (err_terminated_cyc && (wb_ack || wb_err))
        fail("S1: slave responded again after ERR had terminated the cycle");

      if (wb_err)           err_terminated_cyc <= 1'b1;
      else if (!wb_cyc)     err_terminated_cyc <= 1'b0;
    end
  end

  task fail(input [1023:0] msg);
    errors = errors + 1;
    $display("FAIL t=%0t: %0s", $time, msg);
  endtask

  task check(input cond, input [1023:0] msg);
    if (!cond) fail(msg);
  endtask

  always @(posedge clk) begin
    if (!rst) begin
      if (gnt) begin
        sb_addr [sb_wr] = req_addr;
        sb_we   [sb_wr] = req_we;
        sb_be   [sb_wr] = req_be;
        sb_wdata[sb_wr] = req_wdata;
        sb_wr           = sb_wr + 1;
        grants_seen     = grants_seen + 1;
      end

      // C14/C15: per-beat Wishbone control check.  One effective beat is one
      // STB+ACK; beats are serviced in grant order, so beat_idx walks the
      // scoreboard in lock-step with the WB bus.  A write->read or byte-enable
      // change wrongly folded into a running burst surfaces here as a stale
      // wb_we / wb_sel / wb_dat_w that no longer matches the granted request.
      if (check_beats && wb_cyc && wb_stb && wb_ack) begin
        if (beat_idx >= sb_wr) begin
          fail("WB beat acknowledged with no corresponding granted request");
        end else begin
          if (wb_we !== sb_we[beat_idx]) begin
            $display("  beat %0d addr %08x: wb_we=%b expected we=%b",
                     beat_idx, sb_addr[beat_idx], wb_we, sb_we[beat_idx]);
            fail("burst not stopped: wb_we for beat differs from granted request (write/read change)");
          end
          if (sb_we[beat_idx] && (wb_sel !== sb_be[beat_idx])) begin
            $display("  beat %0d addr %08x: wb_sel=%b expected be=%b",
                     beat_idx, sb_addr[beat_idx], wb_sel, sb_be[beat_idx]);
            fail("burst not stopped: wb_sel for beat differs from granted request (byte-enable change)");
          end
          if (sb_we[beat_idx] && (wb_dat_w !== sb_wdata[beat_idx])) begin
            $display("  beat %0d addr %08x: wb_dat_w=%08x expected wdata=%08x",
                     beat_idx, sb_addr[beat_idx], wb_dat_w, sb_wdata[beat_idx]);
            fail("write data for beat differs from granted request");
          end
        end
        beat_idx = beat_idx + 1;
      end

      if (resp_valid) begin
        responses_seen = responses_seen + 1;
        if (responses_seen > grants_seen) begin
          fail("resp_valid without matching prior GNT");
        end else begin
          sb_resp_err[sb_rd] = resp_err;
          // A response that carries resp_err answers a beat the slave refused
          // with ERR, so no read data was transferred and resp_rdata is
          // meaningless.  Only successful reads are data-checked.
          if (!sb_we[sb_rd] && !resp_err) begin
            if (resp_rdata !== mem_data_for_addr(sb_addr[sb_rd])) begin
              $display("  addr %08x  expected %08x  got %08x",
                       sb_addr[sb_rd],
                       mem_data_for_addr(sb_addr[sb_rd]),
                       resp_rdata);
              fail("read response data mismatch");
            end
          end
        end
        sb_rd = sb_rd + 1;
      end

      if (wb_cyc && wb_stb && (wb_bte !== 2'b00))
        fail("wb_bte must be 2'b00 for linear bursts");
    end
  end

  // ---------------------------------------------------------------------------
  // Wishbone slave model
  //
  // slave_adr is the address being tracked for the current burst, updated by
  // the slave itself.  wb_adr is NOT used for burst continuation: the DUT's
  // wb_adr advances via NBA at the same posedge the slave evaluates, so the
  // slave evaluation phase still sees the previous beat's address.
  //
  // ack_beats: -1 = unlimited; N > 0 = N more acks then stop; 0 = stopped.
  // ---------------------------------------------------------------------------
  reg        ack_enable;
  integer    ack_gap;
  integer    ack_countdown;
  integer    ack_beats;
  reg [31:0] slave_adr;
  reg        slave_in_burst;

  // --- Error injection (E-series) ------------------------------------------
  // slave_resp_idx counts every response the slave has produced since reset,
  // ACKs and ERRs alike, so a test can name the beat to fail.
  //   err_beat      : index of the response answered with ERR; -1 disables.
  //   err_on_finish : answer with ERR whenever the DUT is parked in FINISH,
  //                   i.e. on the CTI=111 end-of-burst beat.  Use it only with
  //                   wait states (ack_gap >= 1): the gap guarantees the slave
  //                   produces no response on the BURST->FINISH edge itself, so
  //                   the response the DUT consumes in FINISH is this one.
  integer    slave_resp_idx;
  integer    err_beat;
  reg        err_on_finish;

  // Set when this Wishbone cycle has been terminated by ERR, cleared when the
  // master negates CYC.  ERR ends the cycle in Wishbone B4, so the slave owes
  // no further response on it -- and must not give one.  Without this the
  // adapter's registered CYC/STB (still high for the cycle in which it consumes
  // the ERR) would look like a fresh bus phase and be ACKed, so the same phase
  // would be answered twice: first ERR, then ACK.  See assertion S1.
  reg        slave_cyc_terminated;

  wire       slave_err_now = ((err_beat >= 0) && (slave_resp_idx == err_beat))
                          || (err_on_finish && (dut.wb_state == DUT_FINISH));

  always @(posedge clk) begin
    if (rst) begin
      wb_ack         <= 1'b0;
      wb_err         <= 1'b0;
      wb_dat_r       <= 32'h0;
      slave_adr      <= 32'h0;
      slave_in_burst <= 1'b0;
      ack_countdown  <= 0;
      slave_resp_idx <= 0;
      slave_cyc_terminated <= 1'b0;
    end else begin
      wb_ack <= 1'b0;
      wb_err <= 1'b0;

      if (!wb_cyc) begin
        slave_in_burst       <= 1'b0;
        slave_adr            <= 32'h0;
        ack_countdown        <= 0;
        slave_cyc_terminated <= 1'b0;
      end else if (wb_stb && ack_enable && !slave_cyc_terminated && (ack_beats != 0)) begin
        if (ack_countdown == 0) begin
          if (slave_err_now) begin
            // ERR terminates the cycle: no data is transferred and the burst,
            // if any, is over, so the burst address tracker is dropped.  The
            // data bus is driven with a recognisable poison value that must
            // never reach the Ibex side as a valid response.
            wb_err               <= 1'b1;
            wb_dat_r             <= 32'hdead_e770;
            slave_in_burst       <= 1'b0;
            slave_cyc_terminated <= 1'b1;
          end else if (!slave_in_burst) begin
            wb_dat_r       <= mem_data_for_addr(wb_adr);
            slave_adr      <= wb_adr;
            slave_in_burst <= (wb_cti == 3'b010);
            wb_ack         <= 1'b1;
          end else begin
            wb_dat_r  <= mem_data_for_addr(slave_adr + 32'd4);
            slave_adr <= slave_adr + 32'd4;
            if (wb_cti == 3'b111) slave_in_burst <= 1'b0;
            wb_ack    <= 1'b1;
          end
          slave_resp_idx <= slave_resp_idx + 1;
          ack_countdown  <= ack_gap;
          if (ack_beats > 0) ack_beats = ack_beats - 1;
        end else begin
          ack_countdown <= ack_countdown - 1;
        end
      end
    end
  end

  task set_ack_continuous;
    ack_enable    = 1'b1;
    ack_gap       = 0;
    ack_beats     = -1;
    ack_countdown = 0;
  endtask

  task set_ack_waitstates(input integer n);
    ack_enable    = 1'b1;
    ack_gap       = n;
    ack_beats     = -1;
    ack_countdown = 0;
  endtask

  task set_ack_n_beats(input integer n);
    ack_enable    = 1'b1;
    ack_gap       = 0;
    ack_beats     = n;
    ack_countdown = 0;
  endtask

  task stop_ack;
    ack_enable = 1'b0;
  endtask

  // Answer the (n+1)-th response from now with ERR: n normal responses first,
  // then the error.  n = 0 fails the very next response the slave produces.
  task set_err_after_beats(input integer n);
    err_beat = slave_resp_idx + n;
  endtask

  // Fail whichever beat the DUT services from its FINISH state (CTI=111).
  // Requires wait states; see the err_on_finish comment above.
  task set_err_on_finish;
    err_on_finish = 1'b1;
  endtask

  task clear_err_injection;
    err_beat      = -1;
    err_on_finish = 1'b0;
  endtask

  // ---------------------------------------------------------------------------
  // Ibex request driver
  // ---------------------------------------------------------------------------

  // Hold request stable until gnt is seen (or timeout).
  // Drives signals with blocking assignments on negedge; samples gnt on posedge.
  task hold_req_until_gnt(
    input [31:0]  addr,
    input         we,
    input [3:0]   be,
    input [31:0]  wdata,
    input integer max_cycles
  );
    integer i;
    begin
      for (i = 0; i < max_cycles; i = i + 1) begin
        @(negedge clk);
        req_valid = 1'b1;
        req_addr  = addr;
        req_we    = we;
        req_be    = be;
        req_wdata = wdata;
        @(posedge clk);
        @(negedge clk);
        if (gnt) begin
          req_valid = 1'b0;
          disable hold_req_until_gnt;
        end
      end
      fail("hold_req_until_gnt: timeout");
      @(negedge clk);
      req_valid = 1'b0;
    end
  endtask

  task issue_read(input [31:0] addr);
    hold_req_until_gnt(addr, 1'b0, 4'hf, 32'h0, 50);
  endtask

  task issue_write(
    input [31:0] addr,
    input [3:0]  be,
    input [31:0] wdata
  );
    hold_req_until_gnt(addr, 1'b1, be, wdata, 50);
  endtask

  // Issue N sequential reads keeping req_valid continuously asserted.
  // The address advances as each grant is seen; the IB FSM stays in ACCEPT
  // (never visits STALL), granting every two cycles.  This fills the FIFO
  // fast enough for the WB FSM to observe multiple sequential entries and
  // open a Wishbone burst.
  task issue_burst_reads(
    input [31:0]  base_addr,
    input integer count,
    input integer max_cycles
  );
    integer   remaining;
    integer   waited;
    reg [31:0] cur_addr;
    begin
      remaining = count;
      waited    = 0;
      cur_addr  = base_addr;
      @(negedge clk);
      req_valid = 1'b1;
      req_we    = 1'b0;
      req_be    = 4'hf;
      req_wdata = 32'h0;
      // The loop drives req_addr and samples gnt from the very first posedge
      // after req_valid is asserted, so every grant — including the first —
      // is observed and counted here. Splitting the first request out into a
      // separate pre-loop step would leave a posedge unobserved by this loop
      // while the global scoreboard still counts it, causing grants_seen to
      // run ahead of remaining/gnt tracking (see C6 for the bug this caused).
      while (remaining > 0 && waited < max_cycles) begin
        req_addr = cur_addr;
        @(posedge clk);
        if (gnt) begin
          remaining = remaining - 1;
          cur_addr  = cur_addr + 32'd4;
        end
        waited = waited + 1;
        @(negedge clk);
      end
      req_valid = 1'b0;
      if (remaining > 0) fail("issue_burst_reads: timeout");
    end
  endtask

  task insert_req_gap(input integer cycles);
    @(negedge clk);
    req_valid = 1'b0;
    repeat (cycles) @(posedge clk);
  endtask

  // Issue a back-to-back request stream from the prog_* arrays, holding
  // req_valid continuously and advancing to the next entry on each grant.
  // Continuous, every-other-cycle grants let the FIFO accumulate sequential
  // entries fast enough for the WB FSM to open a real burst — the situation in
  // which a mid-stream we/be change must stop the burst (C14/C15).
  reg [31:0] prog_addr  [0:15];
  reg        prog_we    [0:15];
  reg [3:0]  prog_be    [0:15];
  reg [31:0] prog_wdata [0:15];

  task drive_program(input integer n, input integer max_cycles);
    integer idx;
    integer waited;
    begin
      idx    = 0;
      waited = 0;
      @(negedge clk);
      req_valid = 1'b1;
      while (idx < n && waited < max_cycles) begin
        req_addr  = prog_addr[idx];
        req_we    = prog_we[idx];
        req_be    = prog_be[idx];
        req_wdata = prog_wdata[idx];
        @(posedge clk);
        if (gnt) idx = idx + 1;
        waited = waited + 1;
        @(negedge clk);
      end
      req_valid = 1'b0;
      if (idx < n) fail("drive_program: timeout granting requests");
    end
  endtask

  // ---------------------------------------------------------------------------
  // Test infrastructure
  // ---------------------------------------------------------------------------
  task reset_dut;
    req_valid     = 1'b0;
    req_addr      = 32'h0;
    req_we        = 1'b0;
    req_wdata     = 32'h0;
    req_be        = 4'hf;
    ack_enable    = 1'b0;
    ack_gap       = 0;
    ack_beats     = -1;
    ack_countdown = 0;
    sb_wr         = 0;
    sb_rd         = 0;
    beat_idx      = 0;
    check_beats   = 1'b0;
    check_classic_pop = 1'b0;
    grants_seen   = 0;
    responses_seen = 0;
    err_beat         = -1;
    err_on_finish    = 1'b0;
    wb_cyc_count     = 0;
    watch_addr       = 32'hffff_ffff;   // sentinel: matches no test address
    watch_addr_beats = 0;
    err_beat_addr    = 32'h0;
    err_beat_cti     = 3'b000;
    err_beat_state   = 4'h0;
    err_beats_seen   = 0;
    err_beat_pop        = 1'b0;
    err_beat_fwd        = 1'b0;
    err_beat_fifo_empty = 1'b1;
    err_beat_slot0      = 32'h0;
    gnt_blocked_cycles  = 0;
    rst = 1'b1;
    repeat (5) @(posedge clk);
    rst = 1'b0;
    repeat (2) @(posedge clk);
  endtask

  task start_test(input [1023:0] name);
    test_no = test_no + 1;
    $display("\nTEST %0d: %0s", test_no, name);
    reset_dut();
  endtask

  task wait_responses(input integer n, input integer max_cycles);
    integer i;
    for (i = 0; i < max_cycles; i = i + 1) begin
      @(negedge clk);
      if (responses_seen >= n) disable wait_responses;
    end
    fail("wait_responses: timeout");
  endtask

  // Wait until the DUT enters the CLASSICQ state (single classic transfer).
  task wait_classicq(input integer max_cycles);
    integer i;
    for (i = 0; i < max_cycles; i = i + 1) begin
      @(posedge clk);
      if (dut.wb_state == DUT_CLASSICQ) disable wait_classicq;
    end
    fail("wait_classicq: classic transfer never started");
  endtask

  // Wait until the DUT's WB FSM reaches a given state.
  task wait_wb_state(input [3:0] st, input integer max_cycles);
    integer i;
    for (i = 0; i < max_cycles; i = i + 1) begin
      @(posedge clk);
      if (dut.wb_state == st) disable wait_wb_state;
    end
    fail("wait_wb_state: DUT never reached the expected WB state");
  endtask

  // Check the resp_err flag recorded for the idx-th response (grant order).
  task expect_resp_err(input integer idx, input expected, input [1023:0] msg);
    begin
      if (idx >= responses_seen) begin
        $display("  response %0d never arrived (only %0d seen)", idx, responses_seen);
        fail(msg);
      end else if (sb_resp_err[idx] !== expected) begin
        $display("  response %0d addr %08x: resp_err=%b expected %b",
                 idx, sb_addr[idx], sb_resp_err[idx], expected);
        fail(msg);
      end
    end
  endtask

  task expect_counts(input integer g, input integer r);
    if (grants_seen != g || responses_seen != r)
      $display("  grants=%0d  responses=%0d", grants_seen, responses_seen);
    check(grants_seen   == g, "unexpected grant count");
    check(responses_seen == r, "unexpected response count");
  endtask

  // ---------------------------------------------------------------------------
  // Test scenarios
  // ---------------------------------------------------------------------------

  // C1: Classic single read
  task test_classic_single_read;
    begin
      start_test("C1: classic single read");
      set_ack_continuous();
      issue_read(32'h0000_0100);
      wait_responses(1, 30);
      expect_counts(1, 1);
      check(!wb_cyc, "WB cycle should have completed");
    end
  endtask

  // C2: Classic single write
  task test_classic_single_write;
    begin
      start_test("C2: classic single write with byte enables");
      set_ack_continuous();
      issue_write(32'h0000_1000, 4'b0011, 32'hdead_beef);
      wait_responses(1, 30);
      expect_counts(1, 1);
      check(cap_wb_we    == 1'b1,          "wb_we must be asserted for write");
      check(cap_wb_dat_w == 32'hdead_beef, "wb_dat_w must match req_wdata");
      check(cap_wb_sel   == 4'b0011,       "wb_sel must match req_be");
    end
  endtask

  // C3: Sequential burst, continuous ACK
  task test_burst_continuous_ack;
    begin
      start_test("C3: sequential burst, continuous ACK");
      set_ack_continuous();
      fork
        begin
          issue_burst_reads(32'h0000_0200, 4, 40);
        end
        begin
          wait_responses(4, 120);
        end
      join
      expect_counts(4, 4);
    end
  endtask

  // C4: Sequential burst with WB wait states
  task test_burst_slave_waitstates;
    begin
      start_test("C4: sequential burst with WB wait states");
      set_ack_waitstates(2);
      fork
        begin
          issue_burst_reads(32'h0000_0300, 4, 40);
        end
        begin
          wait_responses(4, 200);
        end
      join
      expect_counts(4, 4);
    end
  endtask

  // C4 regression: resp_valid is a one-cycle pulse; no duplicate during WB gap
  task test_resp_valid_deasserts_between_wb_acks;
    begin
      start_test("C4 regression: resp_valid deasserts between WB acks");
      stop_ack();

      issue_burst_reads(32'h0000_05e8, 2, 20);

      while (!(wb_cyc && wb_stb)) @(posedge clk);

      set_ack_n_beats(1);
      wait_responses(1, 30);
      // resp_valid is 1 at this posedge; must go to 0 on the next.
      @(posedge clk);
      check(resp_valid == 1'b0, "resp_valid stayed high after first response");
      @(posedge clk);
      check(resp_valid == 1'b0, "resp_valid duplicated during WB wait state");

      set_ack_n_beats(1);
      wait_responses(2, 30);
      expect_counts(2, 2);
    end
  endtask

  // C5: Host-side pause (Ibex request gap)
  task test_ibex_req_gap;
    begin
      start_test("C5: host-side pause - no spurious extra response");
      set_ack_continuous();

      issue_read(32'h0000_0400);
      issue_read(32'h0000_0404);

      insert_req_gap(10);
      check(responses_seen <= grants_seen,
            "spurious response during Ibex req gap");

      issue_read(32'h0000_0408);
      wait_responses(3, 80);
      expect_counts(3, 3);
    end
  endtask

  // C6: FIFO full / backpressure
  task test_fifo_full_backpressure;
    integer i;
    integer gnt_count;
    begin
      start_test("C6: FIFO full / backpressure");
      stop_ack();
      gnt_count = 0;

      // Drive sequential reads with req_valid held continuously asserted.
      // req_addr advances only when a grant is seen, so the IB FSM always
      // observes a properly sequential next address and never stalls due to
      // an address gap.  Run for 20 cycles — enough for a depth-4 FIFO to
      // saturate (5 grants × 2 cycles/grant = 10 cycles, plus margin).
      //
      // The loop must see the very first posedge after req_valid is
      // asserted: splitting that first request into a separate step before
      // the loop (as a previous version of this test did) leaves a posedge
      // unobserved by gnt_count while the global scoreboard's grants_seen
      // still counts it, so the FIFO silently accepts one more grant than
      // this task tracks.
      @(negedge clk);
      req_valid = 1'b1;
      req_we    = 1'b0;
      req_be    = 4'hf;
      req_wdata = 32'h0;
      for (i = 0; i < 20; i = i + 1) begin
        req_addr = 32'h0000_0600 + (gnt_count * 4);
        @(posedge clk);
        if (gnt) gnt_count = gnt_count + 1;
        @(negedge clk);
      end
      req_valid = 1'b0;

      // FIFO must be full: gnt stays deasserted for several more cycles.
      repeat (4) @(posedge clk);
      check(gnt == 1'b0,    "gnt must be deasserted when FIFO is full");
      check(gnt_count >= 2, "FIFO must have accepted at least two entries");

      // Drain FIFO.  The scoreboard verifies that responses arrive in grant
      // order and that every resp_rdata matches the corresponding granted address.
      set_ack_continuous();
      wait_responses(gnt_count, 100);
      expect_counts(gnt_count, gnt_count);

      // Granting must resume after the FIFO drains.
      issue_read(32'h0000_0600 + (gnt_count * 4));
      wait_responses(gnt_count + 1, 50);
      expect_counts(gnt_count + 1, gnt_count + 1);
    end
  endtask

  // Supplemental: address break after drained burst (simple variant of C7/C9)
  task test_address_break_after_drained_burst;
    begin
      start_test("address break after drained burst");
      set_ack_continuous();
      fork
        begin issue_burst_reads(32'h0000_0154, 2, 20); end
        begin wait_responses(2, 60); end
      join
      // Non-sequential; FIFO is empty so the DUT grants it immediately.
      issue_read(32'h0000_0084);
      wait_responses(3, 60);
      expect_counts(3, 3);
      check(!wb_cyc, "WB cycle must complete cleanly after break");
    end
  endtask

  // C7: Address break while FIFO non-empty
  task test_address_break_while_fifo_nonempty;
    begin
      start_test("C7: address break while FIFO non-empty");
      stop_ack();
      // Fill FIFO with 0x154 and 0x158; WB cycle starts but stalls (no ack).
      issue_burst_reads(32'h0000_0154, 2, 20);
      // Enable acks so FIFO drains.  Non-sequential 0x084 is held until then.
      set_ack_continuous();
      hold_req_until_gnt(32'h0000_0084, 1'b0, 4'hf, 32'h0, 100);
      wait_responses(3, 100);
      expect_counts(3, 3);
      check(sb_addr[0] == 32'h0000_0154, "first grant: 0x154");
      check(sb_addr[1] == 32'h0000_0158, "second grant: 0x158");
      check(sb_addr[2] == 32'h0000_0084, "third grant: 0x084 after break");
    end
  endtask

  // C8: Address break while Wishbone cycle active
  task test_address_break_while_wb_active;
    begin
      start_test("C8: address break while Wishbone cycle active");
      set_ack_continuous();
      fork
        begin issue_burst_reads(32'h0000_0158, 2, 20); end
        begin @(posedge clk); end  // let burst start before driving break
      join
      // Non-sequential arrives while WB burst is processing 0x158/0x15c.
      // The DUT stalls until the burst completes, then grants 0x084.
      fork
        begin
          hold_req_until_gnt(32'h0000_0084, 1'b0, 4'hf, 32'h0, 100);
        end
        begin
          wait_responses(3, 100);
        end
      join
      expect_counts(3, 3);
      check(sb_addr[2] == 32'h0000_0084,
            "non-seq address must be serviced after WB burst completes");
      check(!wb_cyc, "WB cycle must complete cleanly");
    end
  endtask

  // C9: Address break request must not be swallowed
  // Regression for README bug 4: jump 0x158 → 0x084 lost the 0x084 request.
  task test_address_break_request_retained;
    begin
      start_test("C9: address break request must not be swallowed");
      set_ack_continuous();
      issue_read(32'h0000_0158);
      // Non-sequential 0x084 arrives while 0x158 is in the WB pipeline.
      // The adapter must not discard it.
      hold_req_until_gnt(32'h0000_0084, 1'b0, 4'hf, 32'h0, 100);
      wait_responses(2, 60);
      expect_counts(2, 2);
      check(sb_addr[0] == 32'h0000_0158, "first grant: 0x158");
      check(sb_addr[1] == 32'h0000_0084, "break address must not be swallowed");
    end
  endtask

  // C10: No resp_valid when FIFO empty (phantom response check)
  // Regression for README bug 3: unrequested 0x160 response after 0x15c.
  task test_no_resp_valid_when_fifo_empty;
    begin
      start_test("C10: no resp_valid when FIFO empty");
      set_ack_continuous();
      // Only 0x15c is granted; adapter must not generate a phantom response
      // for the next sequential address 0x160.
      issue_read(32'h0000_015c);
      wait_responses(1, 30);
      repeat (8) @(posedge clk);
      check(resp_valid == 1'b0, "resp_valid must be 0 when no outstanding FIFO entry");
      expect_counts(1, 1);
    end
  endtask

  // C11: First beat of burst must not be cut by sequential-address check
  // Regression for README bugs 1 and 2: fifo_req_addr_q != wb_adr cut the burst
  // after the first beat; the first beat is exempt from the sequential check.
  task test_first_beat_not_cut;
    begin
      start_test("C11: first beat must not be cut by sequential-address check");
      set_ack_continuous();
      // 2-beat burst. If the first-beat cut bug is present, only 1 response arrives.
      fork
        begin issue_burst_reads(32'h0000_0090, 2, 20); end
        begin wait_responses(2, 60); end
      join
      expect_counts(2, 2);
    end
  endtask

  // C12: Later burst beats must be cut if FIFO head is not sequential
  // Regression for README bug 1 (complement): sequential check must work correctly
  // for beats after the first — continuing when sequential, terminating when not.
  task test_later_beats_cut_correctly;
    begin
      start_test("C12: later burst beats cut correctly when FIFO head not sequential");
      set_ack_continuous();
      // 3-beat sequential burst: all three must complete (check continuation).
      fork
        begin issue_burst_reads(32'h0000_0100, 3, 30); end
        begin wait_responses(3, 80); end
      join
      expect_counts(3, 3);
      @(posedge clk);  // wb_cyc NBA from final-beat termination settles here
      check(!wb_stb, "burst must terminate after last sequential beat");
      // Non-sequential follow-up must start a fresh WB cycle.
      issue_read(32'h0000_0200);
      wait_responses(4, 60);
      expect_counts(4, 4);
      check(sb_addr[3] == 32'h0000_0200,
            "non-sequential address must start fresh WB cycle");
    end
  endtask

  // C13: two CLASSIC transfers with incremental addresses, 2nd received later.
  //
  // Two incremental-address reads (A, A+4) are forced down the CLASSIC path and
  // the second must be "received later" — only after the first classic transfer
  // completes — without being swallowed.  This is a behavioural ordering test;
  // the scoreboard (two grants -> two ordered responses with correct data) is
  // the primary check, with a white-box guard against the swallow bug.
  //
  //   1. ACK is withheld and only A is requested.  At PREPARE1 the next entry
  //      is not yet visible in slot1, so no burst opens and the adapter lands in
  //      CLASSICQ servicing A alone; A was popped from the preload buffer in
  //      PREPARE1.  The classic transfer then stalls awaiting ACK.
  //   2. While stalled in CLASSICQ the sequential read A+4 is granted and parks
  //      in slot0 of the preload buffer.
  //   3. ACK is released.  A's classic ACK must complete WITHOUT popping the
  //      preload buffer (which would discard the parked A+4); A+4 is then picked
  //      up as its own classic transfer and responds second.
  //
  // The white-box invariant (check_classic_pop) catches the swallow directly:
  // a preload_buffer_pop coincident with the classic ACK would drop A+4.
  task test_classic_incremental_received_later;
    begin
      start_test("C13: two classic incremental transfers - 2nd received later, no pop on classic ACK");
      check_classic_pop = 1'b1;

      // Stall the first classic transfer so the second request can be parked in
      // the preload buffer while CLASSICQ is active.
      stop_ack();
      issue_read(32'h0000_0200);
      wait_classicq(40);
      check(dut.wb_state == DUT_CLASSICQ, "expected to be in classic transfer");

      // Park the sequential second request while still stalled in CLASSICQ.
      issue_read(32'h0000_0204);
      check(dut.wb_state == DUT_CLASSICQ,
            "must still be in classic transfer after parking 0x204");
      check(grants_seen == 2, "both requests must be granted");
      check(responses_seen == 0,
            "no response may appear before the stalled classic transfer is ACKed");

      // Release ACKs: A completes its classic transfer, then A+4 is serviced as
      // its own classic transfer.  The scoreboard fails if A+4 was swallowed
      // (missing/extra response or data/order mismatch).
      set_ack_continuous();
      wait_responses(2, 60);
      expect_counts(2, 2);

      check(sb_addr[0] == 32'h0000_0200, "first transfer must be 0x200");
      check(sb_addr[1] == 32'h0000_0204, "second transfer must be 0x204, serviced after the first");

      repeat (4) @(posedge clk);
      check(!wb_cyc, "WB must be idle after both classic transfers complete");
      check(responses_seen == 2, "no phantom response after both transfers complete");
    end
  endtask

  // C14 (testbench 2, part 1): write->read change mid-burst must stop the burst.
  //
  // Sequential addresses A, A+4, A+8, but A and A+4 are writes while A+8 is a
  // read.  burst_valid compares addresses only, so it stays high into A+8; a
  // burst that ignores req_we would issue the read beat with stale wb_we=1.
  // The per-beat check requires wb_we/wb_dat_w to match each granted request,
  // so the burst must stop and A+8 must be issued as a fresh read (wb_we=0).
  task test_burst_write_to_read_stops;
    begin
      start_test("C14: burst with write->read change must stop before the read beat");
      check_beats = 1'b1;
      set_ack_continuous();

      prog_addr[0] = 32'h0000_0400; prog_we[0] = 1'b1; prog_be[0] = 4'hf; prog_wdata[0] = 32'h1111_1111;
      prog_addr[1] = 32'h0000_0404; prog_we[1] = 1'b1; prog_be[1] = 4'hf; prog_wdata[1] = 32'h2222_2222;
      prog_addr[2] = 32'h0000_0408; prog_we[2] = 1'b0; prog_be[2] = 4'hf; prog_wdata[2] = 32'h0;

      fork
        begin drive_program(3, 40); end
        begin wait_responses(3, 120); end
      join

      expect_counts(3, 3);
      check(beat_idx == 3, "every granted request must produce exactly one WB beat");
      repeat (4) @(posedge clk);
      check(!wb_cyc, "WB must be idle after the program completes");
    end
  endtask

  // C15 (testbench 2, part 2): byte-enable change mid-burst must stop the burst.
  //
  // Three sequential writes B, B+4, B+8 with byte enables f, 3, f.  A burst
  // latches wb_sel once (to the first beat's f) and never updates it, so the
  // B+4 beat would carry the wrong wb_sel.  The per-beat check requires wb_sel
  // to match each granted write's req_be, so the burst must stop on the change.
  task test_burst_byte_enable_change_stops;
    begin
      start_test("C15: burst with varying byte enable must stop before the differing beat");
      check_beats = 1'b1;
      set_ack_continuous();

      prog_addr[0] = 32'h0000_0500; prog_we[0] = 1'b1; prog_be[0] = 4'hf; prog_wdata[0] = 32'haaaa_aaaa;
      prog_addr[1] = 32'h0000_0504; prog_we[1] = 1'b1; prog_be[1] = 4'h3; prog_wdata[1] = 32'hbbbb_bbbb;
      prog_addr[2] = 32'h0000_0508; prog_we[2] = 1'b1; prog_be[2] = 4'hf; prog_wdata[2] = 32'hcccc_cccc;

      fork
        begin drive_program(3, 40); end
        begin wait_responses(3, 120); end
      join

      expect_counts(3, 3);
      check(beat_idx == 3, "every granted request must produce exactly one WB beat");
      repeat (4) @(posedge clk);
      check(!wb_cyc, "WB must be idle after the program completes");
    end
  endtask

  // C16 (burst write, continuous ACK): clean sequential burst of writes.
  //
  // Positive complement to C3/C4 (which burst reads) and to C14/C15 (which
  // require a burst to STOP on a write->read or byte-enable change).  Here all
  // four requests are writes to sequential addresses A, A+4, A+8, A+12 with the
  // same byte enable and distinct write data, acknowledged continuously.  The
  // addresses are sequential and we/be are consistent, so burst_valid,
  // burst_rw_consistent and burst_be_consistent all stay high and the adapter
  // should open and run a single Wishbone burst to completion.
  //
  // check_beats makes the scoreboard verify, for every acknowledged beat, that
  //   - wb_we matches the granted request (must stay 1 across the burst),
  //   - wb_sel matches the granted byte enable, and
  //   - wb_dat_w matches the granted write data for THAT beat.
  // The last point is the crux: a burst that latches the first beat's write
  // data and never advances it (or advances it out of step) drives stale
  // wb_dat_w on later beats, which surfaces here as a per-beat data mismatch.
  task test_burst_write_continuous_ack;
    begin
      start_test("C16: sequential burst write, continuous ACK");
      check_beats = 1'b1;
      set_ack_continuous();

      prog_addr[0] = 32'h0000_0700; prog_we[0] = 1'b1; prog_be[0] = 4'hf; prog_wdata[0] = 32'h1111_0000;
      prog_addr[1] = 32'h0000_0704; prog_we[1] = 1'b1; prog_be[1] = 4'hf; prog_wdata[1] = 32'h2222_0001;
      prog_addr[2] = 32'h0000_0708; prog_we[2] = 1'b1; prog_be[2] = 4'hf; prog_wdata[2] = 32'h3333_0002;
      prog_addr[3] = 32'h0000_070c; prog_we[3] = 1'b1; prog_be[3] = 4'hf; prog_wdata[3] = 32'h4444_0003;

      fork
        begin drive_program(4, 60); end
        begin wait_responses(4, 160); end
      join

      expect_counts(4, 4);
      check(beat_idx == 4, "every granted write must produce exactly one WB beat");
      repeat (4) @(posedge clk);
      check(!wb_cyc, "WB must be idle after the burst write completes");
    end
  endtask

  // L1: fifo_fwft full-flag latency
  // Requests words until the FIFO reports full (depth-4 base FIFO + 3-stage
  // FWFT output pipeline => 7 outstanding entries before fifo_full; the
  // adapter also pre-reads two while preparing the WB cycle, so ~9 grants).
  //
  // HARD CHECK: fifo_full asserts on the cycle after the filling write
  // (1-cycle SET latency) -- the property the design assumes.
  //
  // EXPERIMENT (reported, not asserted): the user asked to read two words,
  // write one, and see whether fifo_full reacts "next cycle".  It turns out
  // the FWFT output pipeline absorbs the first pop(s) internally before the
  // base FIFO read pointer advances, so fifo_full does NOT clear after only
  // two pops, and reading two then writing one leaves the FIFO non-full.
  // The test measures and prints this FWFT pop-to-clear latency so the real
  // behaviour is visible.
  task test_fifo_full_latency;
    integer fill_grants;
    integer rd_count;
    integer cyc;
    begin
      start_test("L1: fifo_fwft full-flag set latency");
      stop_ack();   // WB side stalls, so granted requests pile up in the FIFO

      // --- Phase 1: fill the FIFO until fifo_full asserts ---
      // Hold req_valid asserted, advancing req_addr per grant, until the base
      // FIFO reports full.  gnt = req_valid & ~fifo_full, so grants stop
      // exactly when fifo_full asserts.
      fill_grants = 0;
      cyc         = 0;
      @(negedge clk);
      req_valid = 1'b1;
      req_we    = 1'b0;
      req_be    = 4'hf;
      req_wdata = 32'h0;
      while (!dut.fifo_full && cyc < 60) begin
        req_addr = 32'h0000_0700 + (fill_grants * 4);
        @(posedge clk);
        if (gnt) fill_grants = fill_grants + 1;
        cyc = cyc + 1;
        @(negedge clk);
      end
      req_valid = 1'b0;

      // fifo_full stays asserted (no pops, no writes), so let the latency
      // monitor register the 0->1 transition it captured during the fill.
      @(posedge clk);
      @(posedge clk);

      check(dut.fifo_full == 1'b1, "L1: FIFO never reached full");
      $display("  L1: fifo_full after %0d grants; measured set latency = %0d cycle(s)",
               fill_grants, fifo_full_set_latency);
      check(fifo_full_set_latency == 1,
            "L1: fifo_full must assert the cycle after the filling write (1-cycle latency)");
      check(gnt == 1'b0, "L1: gnt must be deasserted while FIFO is full");

      // --- Phase 2: pop two words, then keep popping until fifo_full clears ---
      // Re-enable acks so the pending WB cycle advances; each accepted beat
      // pops one FIFO entry (fifo_rd_en high for one cycle).
      rd_count = 0;
      cyc      = 0;
      set_ack_continuous();
      while (rd_count < 2 && cyc < 40) begin
        @(negedge clk);
        if (dut.fifo_rd_en) rd_count = rd_count + 1;
        cyc = cyc + 1;
      end
      check(rd_count == 2, "L1: expected two FIFO reads");
      $display("  L1: after %0d pops fifo_full=%b (FWFT output pipeline absorbs the first pops before the base read pointer advances)",
               rd_count, dut.fifo_full);

      // Keep popping to report the FWFT pop-to-clear latency.
      while (dut.fifo_full && cyc < 40) begin
        @(negedge clk);
        if (dut.fifo_rd_en) rd_count = rd_count + 1;
        cyc = cyc + 1;
      end
      stop_ack();
      check(!dut.fifo_full, "L1: fifo_full never cleared while draining");
      $display("  L1: fifo_full cleared after %0d total pops", rd_count);

      // --- Phase 3: write a single word back and observe full-set latency ---
      @(negedge clk);
      req_valid = 1'b1;
      req_addr  = 32'h0000_07f0;
      req_we    = 1'b0;
      req_be    = 4'hf;
      @(posedge clk);          // single fifo_wr_en here (full is low)
      @(negedge clk);
      req_valid = 1'b0;

      cyc = 0;
      while (!dut.fifo_full && cyc < 5) begin
        @(posedge clk);
        cyc = cyc + 1;
      end
      if (dut.fifo_full)
        $display("  L1: single refill write -> fifo_full re-asserted ~%0d cycle(s) later", cyc);
      else
        $display("  L1: reading two words then writing one leaves fifo_full deasserted (FIFO has free capacity)");

      // Drain so the response path stays consistent for the run as a whole.
      set_ack_continuous();
      repeat (40) @(posedge clk);
    end
  endtask

  // GAP: req_valid dropped to 0 just before the filling grant, then
  // re-asserted.  Verifies no spurious grant during the gap and that fifo_full
  // still asserts exactly one cycle after the (delayed) filling write -- i.e.
  // the 1-cycle set latency is independent of req_valid continuity.
  task test_fifo_full_with_req_gap;
    integer fill_grants;
    integer total_to_full;
    integer cyc;
    begin
      start_test("GAP: req_valid gap before last grant");
      stop_ack();

      // Phase A: discover how many grants are needed to fill (continuous).
      fill_grants = 0;
      cyc         = 0;
      @(negedge clk);
      req_valid = 1'b1; req_we = 1'b0; req_be = 4'hf; req_wdata = 32'h0;
      while (!dut.fifo_full && cyc < 60) begin
        req_addr = 32'h0000_0a00 + (fill_grants * 4);
        @(posedge clk);
        if (gnt) fill_grants = fill_grants + 1;
        cyc = cyc + 1;
        @(negedge clk);
      end
      req_valid = 1'b0;
      total_to_full = fill_grants;
      $display("  GAP: continuous fill needs %0d grants", total_to_full);

      // Phase B: refill, but stop one grant short, insert a req_valid gap,
      // then deliver the final grant.
      reset_dut();
      stop_ack();
      fill_grants = 0;
      cyc         = 0;
      @(negedge clk);
      req_valid = 1'b1; req_we = 1'b0; req_be = 4'hf; req_wdata = 32'h0;
      while (fill_grants < total_to_full - 1 && cyc < 60) begin
        req_addr = 32'h0000_0a00 + (fill_grants * 4);
        @(posedge clk);
        if (gnt) fill_grants = fill_grants + 1;
        cyc = cyc + 1;
        @(negedge clk);
      end
      check(dut.fifo_full == 1'b0, "GAP: must not be full one grant short");

      // Gap: drop req_valid for two cycles; no grant, no full must appear.
      req_valid = 1'b0;
      repeat (2) begin
        @(negedge clk);
        check(gnt == 1'b0,           "GAP: gnt must be 0 while req_valid low");
        check(dut.fifo_full == 1'b0, "GAP: fifo_full must stay 0 during gap");
      end

      // Deliver the final (filling) grant on a single req_valid cycle.
      @(negedge clk);
      req_valid = 1'b1;
      req_addr  = 32'h0000_0a00 + (fill_grants * 4);
      @(posedge clk);                 // filling write sampled here
      check(gnt == 1'b1, "GAP: final grant must be given when req_valid returns");
      @(negedge clk);
      req_valid = 1'b0;
      check(dut.fifo_full == 1'b1, "GAP: fifo_full must be set the cycle after the filling write");

      // Confirm via the latency monitor too (it latches the 0->1 transition
      // one posedge after fifo_full asserts, so allow two edges).
      @(posedge clk);
      @(posedge clk);
      $display("  GAP: measured fifo_full set latency = %0d cycle(s)", fifo_full_set_latency);
      check(fifo_full_set_latency == 1,
            "GAP: 1-cycle set latency must hold despite the req_valid gap");

      set_ack_continuous();
      repeat (40) @(posedge clk);
    end
  endtask

  // P6: no extra fifo_rd_en during FINISH (regression for README bug 6)
  // A sequential burst is followed by a non-sequential request that is held
  // resident in the FIFO while the burst terminates (FSM in FINISH).  README
  // bug 6 was an extra fifo_rd_en at burst end that popped and discarded that
  // trailing request (instruction at 0x648 swallowed).  If that happens the
  // request is granted but never produces a response, so wait_responses below
  // times out.
  task test_finish_no_extra_fifo_rd_en;
    integer granted;
    integer waited;
    reg [31:0] cur;
    begin
      start_test("P6: no extra fifo_rd_en in FINISH (trailing request not swallowed)");
      // Stall the WB side first so all four requests pile up in the FIFO
      // before any of them is serviced.  This guarantees the non-sequential
      // 0x648 is resident in the FIFO when the 0x600/0x604/0x608 burst
      // terminates and the FSM enters FINISH -- exactly the window where the
      // extra fifo_rd_en of README bug 6 would pop and discard 0x648.
      stop_ack();

      // Accumulate 0x600/0x604/0x608 then non-sequential 0x648 (4 grants).
      granted = 0;
      waited  = 0;
      @(negedge clk);
      req_valid = 1'b1;
      req_we    = 1'b0;
      req_be    = 4'hf;
      req_wdata = 32'h0;
      while (granted < 4 && waited < 60) begin
        cur = (granted < 3) ? (32'h0000_0600 + granted * 4) : 32'h0000_0648;
        req_addr = cur;
        @(posedge clk);
        if (gnt) granted = granted + 1;
        waited = waited + 1;
        @(negedge clk);
      end
      req_valid = 1'b0;
      if (granted < 4) fail("P6: not all four requests were granted");

      // Release the WB side: the adapter bursts 0x600/0x604/0x608, then hits
      // the non-sequential 0x648 at the FIFO head and finishes the burst.
      set_ack_continuous();
      wait_responses(4, 120);   // times out if 0x648 was swallowed in FINISH
      expect_counts(4, 4);
      check(sb_addr[0] == 32'h0000_0600, "P6: first grant 0x600");
      check(sb_addr[3] == 32'h0000_0648,
            "P6: trailing non-sequential 0x648 must not be swallowed at burst end");
    end
  endtask

  // C17: fifo_empty in the middle of a burst (no non-sequential terminator)
  //
  // C7/C8 always end a burst with a *real* non-sequential entry, so burst_valid
  // goes false because the live FIFO head is non-contiguous.  Neither test
  // exercises the case where a burst must stop simply because the FIFO ran dry
  // while every queued address was sequential.
  //
  // That is the case this test isolates.  All queued addresses are sequential,
  // so the ONLY reason the burst may terminate is the FIFO becoming empty in the
  // middle of the burst.  The slave acks continuously, so a DUT that keeps
  // bursting whenever burst_valid reads true will over-run the queue and emit a
  // phantom response for an address that was never requested.
  //
  // burst_valid (RTL) is `fifo_req_addr == fifo_req_addr_q + 4`.  When the FWFT
  // FIFO empties, its dout holds the STALE last entry (fifo_fwft_adapter only
  // updates dout_o on a real pop), so burst_valid is a function of stale data
  // once the queue is dry.  The architecture's burst-termination rule (doc §4,
  // R6/R7) requires the burst to stop when no further sequential *stored* request
  // exists -- emptiness, not just a non-contiguous head, must end the burst.
  //
  // Method: stall the slave and pile up a deep run of sequential reads so the WB
  // FSM parks in BURST with several entries queued, then release continuous acks
  // so the whole run drains as ONE long burst from full to empty.  The scoreboard
  // fails on any resp_valid without a matching grant; expect_counts pins exactly
  // one response per granted request.
  task test_fifo_empty_midburst;
    integer granted;
    integer waited;
    begin
      start_test("C17: fifo_empty in the middle of a burst (all addresses sequential)");
      stop_ack();

      // Pile up a deep sequential run while the WB side is stalled.  Grants stop
      // when the FIFO fills; count however many were actually accepted so the
      // test does not depend on the exact FIFO/FWFT depth.
      granted = 0;
      waited  = 0;
      @(negedge clk);
      req_valid = 1'b1;
      req_we    = 1'b0;
      req_be    = 4'hf;
      req_wdata = 32'h0;
      while (granted < 6 && waited < 60) begin
        req_addr = 32'h0000_0800 + granted * 4;   // 0x800, 0x804, 0x808, ...
        @(posedge clk);
        if (gnt) granted = granted + 1;
        waited = waited + 1;
        @(negedge clk);
      end
      req_valid = 1'b0;
      check(granted >= 3, "C17: need at least a 3-deep sequential run to exercise mid-burst empty");

      // Release the WB side: the adapter bursts through the whole sequential run.
      // The burst must terminate when the queue empties -- not continue into a
      // phantom 0x800+granted*4 beat.
      set_ack_continuous();
      wait_responses(granted, 120);   // times out if the burst stalls / loses a beat
      expect_counts(granted, granted);

      // After the queue drains there must be no further response, and the WB
      // cycle must have closed cleanly (R10 graceful-abort is checked globally).
      repeat (8) @(posedge clk);
      check(resp_valid == 1'b0,
            "C17: phantom resp_valid after FIFO emptied mid-burst");
      check(!wb_cyc, "C17: WB cycle must close after the burst drains");
      expect_counts(granted, granted);
      check(sb_addr[0] == 32'h0000_0800, "C17: first grant 0x800");
    end
  endtask

  // C18: mid-window address break with sequential addresses on BOTH sides.
  //
  // Regression for README.md § Cache, encountered problem 8:
  //   "Preload buffer burst_addr_valid logic is tweaked by slot2 (0x88) and
  //    slot 1 (0x84) on a new range but incremental while adapter is still
  //    processing slot 0 (0x15C). Burst is not cancelled."
  //   Solution: "Also check for burst_valid in BURST state."
  //
  // Requests arrive 0x158, 0x15c, 0x084, 0x088.  The first pair is sequential
  // (0x158 -> 0x15c, +4) and the last pair is sequential (0x084 -> 0x088, +4),
  // but the middle step 0x15c -> 0x084 is an address break.  C7/C8/C9/C12 all
  // end a burst with a *single* non-sequential entry; none of them place a
  // second sequential pair immediately after the break, which is what makes
  // this corner distinct.
  //
  // The bug it isolates: PREPARE1 checks slot0->slot1 (0x158->0x15c) to open the
  // burst, and BURST checks slot1->slot2 (after the preload buffer pops, that is
  // 0x084->0x088) to continue it -- so the middle step 0x15c->0x084 is never
  // checked by either.  Because the post-break addresses 0x084/0x088 are
  // themselves sequential, burst_addr_valid_q (slot2 == slot1 + 4) stays high
  // and masks the break.  Only by ALSO checking burst_valid (slot1 == slot0 + 4)
  // in BURST -- the README fix at line 235 -- does the adapter cancel the burst
  // at 0x15c.
  //
  // Detection: if the burst is not cancelled the adapter runs a phantom 0x160
  // beat; the slave returns mem_data_for_addr(0x160), but the scoreboard expects
  // the third granted address 0x084, so the per-response data check fails (and
  // the response stream desynchronises from grant order).  With the fix the
  // burst stops at 0x15c, a fresh WB cycle services 0x084/0x088, and all four
  // responses stay aligned to grant order.
  task test_midburst_break_with_sequential_after;
    integer granted;
    integer waited;
    reg [31:0] addrs [0:3];
    begin
      start_test("C18: mid-window break (0x158,0x15c | 0x084,0x088) must cancel burst at 0x15c");
      stop_ack();

      addrs[0] = 32'h0000_0158;
      addrs[1] = 32'h0000_015c;
      addrs[2] = 32'h0000_0084;
      addrs[3] = 32'h0000_0088;

      // Pile all four into the FIFO/preload buffer while the WB side is stalled,
      // so when acks are released the adapter reaches a BURST cycle with
      // slot0=0x15c, slot1=0x084, slot2=0x088 resident -- the exact slot window
      // the bug mis-evaluates.
      granted = 0;
      waited  = 0;
      @(negedge clk);
      req_valid = 1'b1;
      req_we    = 1'b0;
      req_be    = 4'hf;
      req_wdata = 32'h0;
      while (granted < 4 && waited < 60) begin
        req_addr = addrs[granted];
        @(posedge clk);
        if (gnt) granted = granted + 1;
        waited = waited + 1;
        @(negedge clk);
      end
      req_valid = 1'b0;
      if (granted < 4) fail("C18: not all four requests were granted");

      // Release the WB side and drain.  The scoreboard verifies each response's
      // data against its granted address, so a phantom 0x160 beat fails there.
      set_ack_continuous();
      wait_responses(4, 160);
      expect_counts(4, 4);

      check(sb_addr[0] == 32'h0000_0158, "C18: first grant 0x158");
      check(sb_addr[1] == 32'h0000_015c, "C18: second grant 0x15c");
      check(sb_addr[2] == 32'h0000_0084, "C18: third grant 0x084 (after the break)");
      check(sb_addr[3] == 32'h0000_0088, "C18: fourth grant 0x088");

      repeat (8) @(posedge clk);
      check(resp_valid == 1'b0, "C18: phantom resp_valid after both windows drain");
      check(!wb_cyc, "C18: WB cycle must close after the run drains");
    end
  endtask


  // C19: I-cache wrap-around fill after a burst has started.
  //
  // Regression for the CoreMark -O3 hang (sw/coremark/README.md).  The request
  // and ACK timing below is replayed cycle by cycle from the SoC VCD
  // (minsoc_rv_top, ICache=1) around the fill that put a wrong word into the
  // I-cache.  The I-cache prefetches 0x71a8..0x71b4, then -- before the first
  // burst ACK -- re-requests the line critical-word-first: 0x71ac, 0x71a8,
  // 0x71b0, ...  The step 0x71b4 -> 0x71ac is an address break sitting behind a
  // running burst.
  //
  // Failure mechanism: on the ACK of 0x71b0 the visible window is
  // slot0=0x71b0, slot1=0x71b4, slot2 empty, and the break 0x71ac is at the
  // FIFO head.  slot2 is empty and the FIFO is not being forwarded on that
  // edge (fifo_forward=0), so the FIFO head is never compared (burst_valid_qq
  // is gated by fifo_forward) and the burst continues.  It is only closed on
  // the next ACK, after wb_adr has already advanced to 0x71b8: FINISH then
  // transfers 0x71b8 and returns its data as the response to 0x71ac.  In the
  // SoC the I-cache stores that word and the CPU loops forever.
  //
  // Expected: every response matches its granted address (scoreboard), and
  // 0x71b8 is transferred on the bus exactly once -- for its own request.
  // Shared by C19 and C20: set when a burst ACK sees the window in which the
  // pre-fix adapter missed an address break -- slot1 valid, slot2 empty, a
  // non-sequential request at the FIFO head and no FIFO forward on that edge.
  // The tests assert it so they prove they reached that window.
  reg        break_window_seen;

  always @(posedge clk) begin
    if (!rst && dut.wb_state == DUT_BURST && wb_ack &&
        dut.slot1_valid && !dut.slot2_valid && !dut.fifo_empty && !dut.fifo_forward &&
        dut.fifo_req_addr != dut.slot1_addr + 32'd4)
      break_window_seen = 1'b1;
  end

  task test_icache_wrap_fill_behind_burst;
    // Schedule from the SoC VCD (cycle numbers relative to the 0x71a4 grant).
    // A request is presented from its cycle on and held until granted.
    localparam integer N = 11;
    integer    req_cyc  [0:N-1];
    reg [31:0] req_adr  [0:N-1];
    integer    idx;
    integer    cyc;
    begin
      start_test("C19: I-cache wrap fill (0x71b4 -> 0x71ac) behind a running burst");
      stop_ack();
      break_window_seen = 1'b0;
      watch_addr       = 32'h0000_71b8;

      req_cyc[0]  =  0; req_adr[0]  = 32'h0000_71a4;  // classic transfer in flight
      req_cyc[1]  =  6; req_adr[1]  = 32'h0000_71a8;  // I-cache prefetch, line 0x71a8
      req_cyc[2]  =  7; req_adr[2]  = 32'h0000_71ac;
      req_cyc[3]  =  9; req_adr[3]  = 32'h0000_71b0;  // line 0x71b0
      req_cyc[4]  = 10; req_adr[4]  = 32'h0000_71b4;
      req_cyc[5]  = 18; req_adr[5]  = 32'h0000_71ac;  // break: refetch, critical word first
      req_cyc[6]  = 19; req_adr[6]  = 32'h0000_71a8;  // wrap within the 8-byte line
      req_cyc[7]  = 20; req_adr[7]  = 32'h0000_71b0;
      req_cyc[8]  = 21; req_adr[8]  = 32'h0000_71b4;
      req_cyc[9]  = 25; req_adr[9]  = 32'h0000_71b8;
      req_cyc[10] = 26; req_adr[10] = 32'h0000_71bc;

      idx = 0;
      cyc = 0;
      @(negedge clk);
      req_we    = 1'b0;
      req_be    = 4'hf;
      req_wdata = 32'h0;
      while ((idx < N || responses_seen < N) && cyc < 120) begin
        // Slave: one ACK for the classic 0x71a4 (lands on cycle 10), then a
        // stall until the burst that follows gets its first ACK on cycle 20
        // and continuous ACKs from there on -- as the SoC RAM behaved.
        if (cyc == 8)  set_ack_n_beats(1);
        if (cyc == 18) set_ack_continuous();

        req_valid = (idx < N) && (cyc >= req_cyc[idx]);
        if (idx < N) req_addr = req_adr[idx];
        @(posedge clk);
        if (gnt) idx = idx + 1;
        cyc = cyc + 1;
        @(negedge clk);
      end
      req_valid = 1'b0;
      if (idx < N) fail("C19: not all requests were granted");

      wait_responses(N, 60);
      expect_counts(N, N);
      check(break_window_seen,
            "C19: stimulus did not reach the window slot1 valid / slot2 empty / non-sequential FIFO head");
      if (watch_addr_beats != 1)
        $display("  0x71b8 transferred %0d times on the bus", watch_addr_beats);
      check(watch_addr_beats == 1,
            "C19: burst ran past 0x71b4 into 0x71b8 although the next request was 0x71ac");

      repeat (8) @(posedge clk);
      check(resp_valid == 1'b0, "C19: phantom resp_valid after the run drains");
      check(!wb_cyc, "C19: WB cycle must close after the run drains");
    end
  endtask

  // C20: jump target granted just before the first burst ACK.
  //
  // Second regression for the same adapter hole as C19, here reached by a plain
  // jump instead of an I-cache wrap fill.  Schedule replayed from the SoC VCD
  // of CoreMark (ITERATIONS=10) on the pre-fix adapter, where assertion A2
  // fired: the adapter is idle, four sequential fetches 0xdc88..0xdc94 are
  // granted (pairs with one idle cycle), the burst starts and the RAM stalls,
  // and a single jump target 0xd274 is granted one cycle before the first ACK,
  // after which the core pauses.  On the ACK of 0xdc90 the window is
  // slot0=0xdc90, slot1=0xdc94, slot2 empty, 0xd274 at the FIFO head and
  // fifo_forward=0, so the pre-fix adapter continued the burst into 0xdc98 --
  // an address nobody requested -- and answered 0xd274 with its data.
  //
  // Expected: responses match their granted addresses (scoreboard), 0xdc98 is
  // never transferred, and the follow-on fetches after the jump are served.
  task test_jump_before_first_burst_ack;
    localparam integer N = 7;
    integer    req_cyc  [0:N-1];
    reg [31:0] req_adr  [0:N-1];
    integer    idx;
    integer    cyc;
    begin
      start_test("C20: jump target (0xdc94 -> 0xd274) granted just before the first burst ACK");
      stop_ack();
      break_window_seen = 1'b0;
      watch_addr        = 32'h0000_dc98;

      // Cycle numbers relative to the 0xdc88 grant, as in the SoC VCD.
      req_cyc[0] =  0; req_adr[0] = 32'h0000_dc88;  // sequential fetch, adapter idle
      req_cyc[1] =  1; req_adr[1] = 32'h0000_dc8c;
      req_cyc[2] =  3; req_adr[2] = 32'h0000_dc90;
      req_cyc[3] =  4; req_adr[3] = 32'h0000_dc94;
      req_cyc[4] = 12; req_adr[4] = 32'h0000_d274;  // jump target, one cycle before the first ACK
      req_cyc[5] = 20; req_adr[5] = 32'h0000_d278;  // fetches continuing after the jump
      req_cyc[6] = 21; req_adr[6] = 32'h0000_d27c;

      idx = 0;
      cyc = 0;
      @(negedge clk);
      req_we    = 1'b0;
      req_be    = 4'hf;
      req_wdata = 32'h0;
      while ((idx < N || responses_seen < N) && cyc < 120) begin
        // Slave: the burst is stalled until its first ACK on cycle 13, then
        // ACKs continuously -- as the SoC RAM behaved.
        if (cyc == 12) set_ack_continuous();

        req_valid = (idx < N) && (cyc >= req_cyc[idx]);
        if (idx < N) req_addr = req_adr[idx];
        @(posedge clk);
        if (gnt) idx = idx + 1;
        cyc = cyc + 1;
        @(negedge clk);
      end
      req_valid = 1'b0;
      if (idx < N) fail("C20: not all requests were granted");

      wait_responses(N, 60);
      expect_counts(N, N);
      check(break_window_seen,
            "C20: stimulus did not reach the window slot1 valid / slot2 empty / non-sequential FIFO head");
      if (watch_addr_beats != 0)
        $display("  0xdc98 transferred %0d times on the bus", watch_addr_beats);
      check(watch_addr_beats == 0,
            "C20: burst ran past 0xdc94 into 0xdc98, which was never requested");

      repeat (8) @(posedge clk);
      check(resp_valid == 1'b0, "C20: phantom resp_valid after the run drains");
      check(!wb_cyc, "C20: WB cycle must close after the run drains");
    end
  endtask


  // ===========================================================================
  // E-series: Wishbone bus errors (wb_err)
  //
  // ibex_wb_host_adapter forwards wb_err to the Ibex memory interface as
  // resp_err.  Because an ERR terminates the Wishbone cycle, it also ends any
  // burst in progress, which raises two obligations the E-series pins down:
  //
  //   (a) Continuation.  Every request that was already GRANTED before the
  //       error still owes exactly one response (R5 / grant-response count).
  //       Killing the bus cycle must not drop the requests queued behind the
  //       failing one -- they have to be serviced by a fresh Wishbone cycle.
  //
  //   (b) No replay.  The request that errored is retired by its (errored)
  //       response.  It must NOT be left in the preload buffer to become the
  //       first transfer of the next Wishbone cycle, which would both re-drive
  //       a known-bad address and shift every later response off by one.
  //
  // Both are checked structurally: wb_cyc_addr[] pins the start address of each
  // Wishbone cycle, and watch_addr_beats counts every terminated beat at the
  // errored address (which must stay 1).  err_beat_cti / err_beat_state make
  // each test prove the error landed in the FSM phase it means to cover.
  // ===========================================================================

  // E1: ERR on a CLASSIC transfer.
  //
  // 0x300 is driven down the CLASSIC path (as in C13: the WB side is stalled so
  // no second entry is visible at PREPARE1 and no burst opens), then 0x304 and
  // 0x308 are granted while that classic transfer is still stalled -- they are
  // owed responses no matter how 0x300 ends.  The bus is then released with an
  // ERR on the very first slave response, i.e. on the classic 0x300 beat.
  task test_classic_err_forwarded_and_continues;
    begin
      start_test("E1: ERR on classic transfer - forwarded, queued requests continue, no replay");
      stop_ack();

      issue_read(32'h0000_0300);
      wait_classicq(40);
      check(dut.wb_state == DUT_CLASSICQ, "E1: expected a classic transfer for 0x300");

      // Park two more requests behind the stalled classic transfer.
      issue_read(32'h0000_0304);
      issue_read(32'h0000_0308);
      check(dut.wb_state == DUT_CLASSICQ,
            "E1: must still be in the classic transfer after parking 0x304/0x308");
      check(grants_seen == 3, "E1: all three requests must be granted");
      check(responses_seen == 0,
            "E1: no response before the stalled classic transfer terminates");

      watch_addr = 32'h0000_0300;
      set_err_after_beats(0);   // fail the next (i.e. the classic) response
      set_ack_continuous();

      wait_responses(3, 120);
      expect_counts(3, 3);

      // The error must be visible on the Ibex side, and only there.
      check(err_beats_seen == 1, "E1: exactly one ERR must have been taken");
      check(err_beat_state == DUT_CLASSICQ, "E1: the ERR must have been consumed in CLASSICQ");
      check(err_beat_cti == 3'b000, "E1: a classic transfer must drive CTI=000");
      check(err_beat_addr == 32'h0000_0300, "E1: the ERR must belong to the 0x300 beat");

      expect_resp_err(0, 1'b1, "E1: wb_err on the classic beat must be forwarded as resp_err");
      expect_resp_err(1, 1'b0, "E1: 0x304 must respond without error after the failed 0x300");
      expect_resp_err(2, 1'b0, "E1: 0x308 must respond without error after the failed 0x300");

      check(sb_addr[0] == 32'h0000_0300, "E1: first grant 0x300");
      check(sb_addr[1] == 32'h0000_0304, "E1: second grant 0x304");
      check(sb_addr[2] == 32'h0000_0308, "E1: third grant 0x308");

      // (b) no replay, (a) continuation.
      check(watch_addr_beats == 1,
            "E1: the errored request 0x300 was driven on the bus more than once");
      check(wb_cyc_count >= 2,
            "E1: a new Wishbone cycle must service the requests queued behind the error");
      check(wb_cyc_addr[1] == 32'h0000_0304,
            "E1: the cycle after the error must start at 0x304, not replay the errored 0x300");

      repeat (8) @(posedge clk);
      check(resp_valid == 1'b0, "E1: phantom resp_valid after the queue drains");
      check(!wb_cyc, "E1: WB must be idle after the queue drains");
      expect_counts(3, 3);
    end
  endtask

  // E2: ERR on a burst beat (CTI=010), mid-burst.
  //
  // Six sequential reads 0x800..0x814 are piled up while the WB side is
  // stalled, so releasing the bus opens one long burst.  The second slave
  // response is an ERR, hitting the 0x804 beat while 0x808..0x814 are still
  // queued behind it.  The burst has to stop there (the remaining beats can
  // never be delivered on that cycle), but the four requests behind the failing
  // one are already granted and must still be serviced -- by a fresh Wishbone
  // cycle that starts at 0x808, NOT by replaying 0x804.
  //
  // The R10 monitor above allows the CYC drop here because it answers an ERR.
  task test_burst_err_aborts_and_continues;
    integer granted;
    integer waited;
    begin
      start_test("E2: ERR mid-burst - burst stops, granted requests continue, no replay");
      stop_ack();

      granted = 0;
      waited  = 0;
      @(negedge clk);
      req_valid = 1'b1;
      req_we    = 1'b0;
      req_be    = 4'hf;
      req_wdata = 32'h0;
      while (granted < 6 && waited < 60) begin
        req_addr = 32'h0000_0800 + granted * 4;
        @(posedge clk);
        if (gnt) granted = granted + 1;
        waited = waited + 1;
        @(negedge clk);
      end
      req_valid = 1'b0;
      if (granted < 6) fail("E2: not all six requests were granted");

      // One good beat (0x800), then ERR on the next (0x804).
      watch_addr = 32'h0000_0804;
      set_err_after_beats(1);
      set_ack_continuous();

      // (a) continuation: every granted request still owes one response.
      wait_responses(6, 200);
      expect_counts(6, 6);

      check(err_beats_seen == 1, "E2: exactly one ERR must have been taken");
      check(err_beat_state == DUT_BURST, "E2: the ERR must have been consumed in BURST");
      check(err_beat_cti == 3'b010, "E2: the errored beat must be a burst beat (CTI=010)");
      check(err_beat_addr == 32'h0000_0804, "E2: the ERR must belong to the 0x804 beat");

      expect_resp_err(0, 1'b0, "E2: the first burst beat must respond without error");
      expect_resp_err(1, 1'b1, "E2: wb_err on a burst beat must be forwarded as resp_err");
      expect_resp_err(2, 1'b0, "E2: 0x808 must respond without error after the aborted burst");
      expect_resp_err(3, 1'b0, "E2: 0x80c must respond without error after the aborted burst");
      expect_resp_err(4, 1'b0, "E2: 0x810 must respond without error after the aborted burst");
      expect_resp_err(5, 1'b0, "E2: 0x814 must respond without error after the aborted burst");

      // (b) no replay.
      check(watch_addr_beats == 1,
            "E2: the errored beat 0x804 was driven on the bus more than once");
      check(wb_cyc_count >= 2,
            "E2: a new Wishbone cycle must service the requests queued behind the error");
      check(wb_cyc_addr[1] == 32'h0000_0808,
            "E2: the cycle after the error must start at 0x808, not replay the errored 0x804");

      repeat (8) @(posedge clk);
      check(resp_valid == 1'b0, "E2: phantom resp_valid after the run drains");
      check(!wb_cyc, "E2: WB cycle must close after the run drains");
      expect_counts(6, 6);
    end
  endtask

  // E3: ERR on the end-of-burst beat serviced from FINISH (CTI=111).
  //
  // FINISH is the distinct case: the burst has already been terminated by the
  // adapter itself (CTI=111 is driven, the preload buffer has been popped) and
  // the FSM is only waiting for the last beat to be acknowledged.  An ERR
  // arriving there must still be forwarded as resp_err for that last beat, and
  // the request that follows the burst must still be serviced.
  //
  // Layout: 0x900/0x904/0x908 sequential, then non-sequential 0x9c0 (the same
  // shape as P6).  The 0x9c0 entry is what makes the adapter close the burst.
  // Note WHERE it closes: the BURST state looks ahead as far as slot2, so on
  // the very first ACK it already sees slot0=0x904, slot1=0x908, slot2=0x9c0
  // and burst_valid_q (slot2 == slot1 + 4) is false.  The burst is therefore
  // terminated two beats ahead of the break and 0x904 -- not 0x908 -- is the
  // beat serviced from FINISH with CTI=111.
  //
  // That leaves BOTH 0x908 and 0x9c0 already granted behind the failing beat,
  // so this test covers continuation across two further transfers as well as
  // the FINISH error itself.  err_beat_cti / err_beat_state are the checks that
  // prove the error really landed in FINISH; the address checks additionally
  // pin the burst length, so a change in the lookahead shows up here.
  //
  // One wait state is required for err_on_finish to be unambiguous: it makes
  // the slave idle on the BURST->FINISH edge, so the response the DUT consumes
  // while parked in FINISH is the one injected here.
  task test_burst_finish_err_and_continues;
    integer granted;
    integer waited;
    reg [31:0] addrs [0:3];
    begin
      start_test("E3: ERR on the FINISH beat (CTI=111) - forwarded, trailing request continues");
      stop_ack();

      addrs[0] = 32'h0000_0900;
      addrs[1] = 32'h0000_0904;
      addrs[2] = 32'h0000_0908;   // last sequential beat -> serviced from FINISH
      addrs[3] = 32'h0000_09c0;   // non-sequential: ends the burst, must survive

      granted = 0;
      waited  = 0;
      @(negedge clk);
      req_valid = 1'b1;
      req_we    = 1'b0;
      req_be    = 4'hf;
      req_wdata = 32'h0;
      while (granted < 4 && waited < 60) begin
        req_addr = addrs[granted];
        @(posedge clk);
        if (gnt) granted = granted + 1;
        waited = waited + 1;
        @(negedge clk);
      end
      req_valid = 1'b0;
      if (granted < 4) fail("E3: not all four requests were granted");

      watch_addr = 32'h0000_0904;   // the beat FINISH services (see above)
      set_err_on_finish();
      set_ack_waitstates(1);

      wait_responses(4, 250);
      expect_counts(4, 4);

      check(err_beats_seen == 1, "E3: exactly one ERR must have been taken");
      check(err_beat_state == DUT_FINISH, "E3: the ERR must have been consumed in FINISH");
      check(err_beat_cti == 3'b111, "E3: the FINISH beat must drive CTI=111 (end-of-burst)");
      check(err_beat_addr == 32'h0000_0904, "E3: the ERR must belong to the 0x904 (FINISH) beat");

      expect_resp_err(0, 1'b0, "E3: the first burst beat must respond without error");
      expect_resp_err(1, 1'b1, "E3: wb_err in FINISH must be forwarded as resp_err");
      expect_resp_err(2, 1'b0, "E3: the trailing 0x908 must respond without error");
      expect_resp_err(3, 1'b0, "E3: the trailing 0x9c0 must respond without error");

      check(sb_addr[2] == 32'h0000_0908, "E3: third grant 0x908");
      check(sb_addr[3] == 32'h0000_09c0, "E3: fourth grant 0x9c0");

      // (b) no replay, (a) continuation.
      check(watch_addr_beats == 1,
            "E3: the errored FINISH beat 0x904 was driven on the bus more than once");
      check(wb_cyc_count >= 2,
            "E3: a new Wishbone cycle must service the requests queued behind the error");
      check(wb_cyc_addr[1] == 32'h0000_0908,
            "E3: the cycle after the FINISH error must start at 0x908, not replay 0x904");

      clear_err_injection();
      repeat (8) @(posedge clk);
      check(resp_valid == 1'b0, "E3: phantom resp_valid after the FINISH error");
      check(!wb_cyc, "E3: WB cycle must close after the FINISH error");
      expect_counts(4, 4);
    end
  endtask

  // E4: ERR on the FIRST beat of a burst, before any beat has been acknowledged.
  //
  // E2 fails the second beat, so by then the burst is in steady state: an ACK
  // has already been taken and the per-beat pop bookkeeping has run once.  The
  // first beat is a different path on both counts:
  //
  //   - its preload-buffer pop was issued by PREPARE1, not by a preceding ACK,
  //     so no pop-on-ack has happened yet inside BURST; and
  //   - the RTL uses resp_valid as the "we acked previously and consequently
  //     popped the buffer" flag (ibex_wb_host_adapter.v, BURST/wb_ack branch),
  //     and resp_valid is 0 only here.
  //
  // So this is the one case where a burst dies with no successful beat at all.
  // The failure it isolates is an off-by-one in what the error retires: the
  // errored response must belong to the burst's OWN first request (0xa00), and
  // the next Wishbone cycle must resume at the second one (0xa04).  Retiring
  // one request too many would restart at 0xa08 and silently drop 0xa04;
  // retiring one too few would replay 0xa00.  Both show up here, the first as a
  // wrong cycle-start address plus a response-count shortfall, the second on
  // watch_addr_beats.
  //
  // This is the burst-error analogue of C11: the first beat is special, so it
  // gets its own scenario rather than being assumed to behave like the rest.
  task test_burst_first_beat_err;
    integer granted;
    integer waited;
    begin
      start_test("E4: ERR on the first burst beat - nothing acked yet, queue must still continue");
      stop_ack();

      granted = 0;
      waited  = 0;
      @(negedge clk);
      req_valid = 1'b1;
      req_we    = 1'b0;
      req_be    = 4'hf;
      req_wdata = 32'h0;
      while (granted < 6 && waited < 60) begin
        req_addr = 32'h0000_0a00 + granted * 4;
        @(posedge clk);
        if (gnt) granted = granted + 1;
        waited = waited + 1;
        @(negedge clk);
      end
      req_valid = 1'b0;
      if (granted < 6) fail("E4: not all six requests were granted");

      // Fail the very first response the slave produces: the burst's opening
      // beat, with resp_valid still 0 and no pop-on-ack yet performed.
      watch_addr = 32'h0000_0a00;
      set_err_after_beats(0);
      set_ack_continuous();

      wait_responses(6, 200);
      expect_counts(6, 6);

      check(err_beats_seen == 1, "E4: exactly one ERR must have been taken");
      check(err_beat_state == DUT_BURST, "E4: the ERR must have been consumed in BURST");
      check(err_beat_cti == 3'b010, "E4: the errored beat must be a burst beat (CTI=010)");
      check(err_beat_addr == 32'h0000_0a00, "E4: the ERR must belong to the opening 0xa00 beat");

      expect_resp_err(0, 1'b1, "E4: wb_err on the opening burst beat must be forwarded as resp_err");
      expect_resp_err(1, 1'b0, "E4: 0xa04 must respond without error after the aborted burst");
      expect_resp_err(2, 1'b0, "E4: 0xa08 must respond without error after the aborted burst");
      expect_resp_err(3, 1'b0, "E4: 0xa0c must respond without error after the aborted burst");
      expect_resp_err(4, 1'b0, "E4: 0xa10 must respond without error after the aborted burst");
      expect_resp_err(5, 1'b0, "E4: 0xa14 must respond without error after the aborted burst");

      check(sb_addr[1] == 32'h0000_0a04, "E4: second grant 0xa04");
      check(watch_addr_beats == 1,
            "E4: the errored opening beat 0xa00 was driven on the bus more than once");
      check(wb_cyc_count >= 2,
            "E4: a new Wishbone cycle must service the requests queued behind the error");
      check(wb_cyc_addr[1] == 32'h0000_0a04,
            "E4: the cycle after the error must resume at 0xa04 - not replay 0xa00, not skip to 0xa08");

      repeat (8) @(posedge clk);
      check(resp_valid == 1'b0, "E4: phantom resp_valid after the run drains");
      check(!wb_cyc, "E4: WB cycle must close after the run drains");
      expect_counts(6, 6);
    end
  endtask

  // E5: ERR mid-burst while the preload buffer is popped and refilled on the
  //     same edge, with the FIFO head consumed as lookahead (fifo_forward).
  //
  // E2/E4 error a burst that is draining a queue nobody is refilling.  This one
  // keeps the Ibex side pushing for the whole test, so the FIFO stays full, the
  // burst runs at one beat per cycle, and on every beat the preload buffer pops
  // slot0 and reads the FIFO on the SAME edge -- the fifo_forward path, in which
  // fifo_dout is consumed as the third-word lookahead (burst_valid_qq).
  //
  // The question this settles: at the error edge slot0 STILL HOLDS the address
  // that is erroring on the bus, so retiring it requires a preload-buffer pop.
  // The error path never issues one.  It works because the pop was already
  // scheduled by the PREVIOUS beat's ACK and lands on this very edge --
  // `preload_buffer_pop <= 1'b0` at the top of the BURST block cannot cancel it,
  // since the buffer sampled the pop during the cycle that is now ending.
  //
  // That makes correct behaviour here depend on a cross-beat timing relationship
  // rather than on anything the error handling does, which is exactly the kind
  // of thing that breaks silently. The white-box checks below (err_beat_pop,
  // err_beat_fwd) fail if the scenario stops reaching that path, so the test
  // cannot quietly decay into a duplicate of E2.
  task test_burst_err_under_backpressure;
    integer n;
    begin
      start_test("E5: ERR mid-burst under back pressure (buffer popped and refilled on one edge)");
      stop_ack();

      watch_addr = 32'h0000_1008;   // third beat of the run: the one that errors

      fork
        // Keep requesting for the whole test so the FIFO never drains.
        begin : drv
          n = 0;
          @(negedge clk);
          req_valid = 1'b1;
          req_we    = 1'b0;
          req_be    = 4'hf;
          req_wdata = 32'h0;
          while (n < 20) begin
            req_addr = 32'h0000_1000 + n * 4;
            @(posedge clk);
            if (gnt) n = n + 1;
            @(negedge clk);
          end
          req_valid = 1'b0;
        end
        // Let the FIFO saturate first, then run the burst and fail beat 3.
        begin : bus
          repeat (14) @(posedge clk);
          set_err_after_beats(2);
          set_ack_continuous();
        end
      join

      wait_responses(20, 400);
      expect_counts(20, 20);

      // The scenario really was what it claims to be.
      check(gnt_blocked_cycles > 0,
            "E5: no back pressure occurred - the FIFO never went full, scenario not reached");
      check(err_beats_seen == 1, "E5: exactly one ERR must have been taken");
      check(err_beat_state == DUT_BURST, "E5: the ERR must have been consumed in BURST");
      check(err_beat_cti == 3'b010, "E5: the errored beat must be a burst beat (CTI=010)");
      check(err_beat_addr == 32'h0000_1008, "E5: the ERR must belong to the 0x1008 beat");
      check(err_beat_fifo_empty == 1'b0,
            "E5: the FIFO must be non-empty at the error - the refill path is the point");
      check(err_beat_fwd == 1'b1,
            "E5: fifo_forward must be active at the error (pop + FIFO read on the same edge)");

      // The crux: slot0 still holds the erroring address, and the pop that
      // retires it is in flight on this edge.
      check(err_beat_slot0 == 32'h0000_1008,
            "E5: slot0 should still hold the erroring request at the error edge");
      check(err_beat_pop == 1'b1,
            "E5: the pop retiring the errored request must be in flight at the error edge");

      expect_resp_err(2, 1'b1, "E5: wb_err must be forwarded as resp_err on the third response");
      expect_resp_err(1, 1'b0, "E5: the beat before the error must respond without error");
      expect_resp_err(3, 1'b0, "E5: the beat after the error must respond without error");

      // No replay, and the queue continues from the request after the errored one.
      check(watch_addr_beats == 1,
            "E5: the errored beat 0x1008 was driven on the bus more than once");
      check(wb_cyc_addr[1] == 32'h0000_100c,
            "E5: the cycle after the error must resume at 0x100c");

      repeat (8) @(posedge clk);
      check(resp_valid == 1'b0, "E5: phantom resp_valid after the run drains");
      check(!wb_cyc, "E5: WB cycle must close after the run drains");
      expect_counts(20, 20);
    end
  endtask

  // ---------------------------------------------------------------------------
  // Top-level
  // ---------------------------------------------------------------------------
  // +testcase=<tag> selects a single test; omitting the plusarg runs all.
  // Tags: C1 C2 C3 C4 C4r C5 C6 supp C7 C8 C9 C10 C11 C12 C13 C14 C15 C16 L1 GAP P6 C17 C18 C19 C20
  //       E1 E2 E3 E4 E5 (Wishbone bus errors)
  // The same plusarg names the VCD file when +vcd is also given (vlog_tb_utils).
  initial begin
    errors  = 0;
    test_no = 0;

    if (!$value$plusargs("testcase=%s", testcase_filter))
      testcase_filter = "";

    if (testcase_filter == "" || testcase_filter == "C1")   test_classic_single_read();
    if (testcase_filter == "" || testcase_filter == "C2")   test_classic_single_write();
    if (testcase_filter == "" || testcase_filter == "C3")   test_burst_continuous_ack();
    if (testcase_filter == "" || testcase_filter == "C4")   test_burst_slave_waitstates();
    if (testcase_filter == "" || testcase_filter == "C4r")  test_resp_valid_deasserts_between_wb_acks();
    if (testcase_filter == "" || testcase_filter == "C5")   test_ibex_req_gap();
    if (testcase_filter == "" || testcase_filter == "C6")   test_fifo_full_backpressure();
    if (testcase_filter == "" || testcase_filter == "supp") test_address_break_after_drained_burst();
    if (testcase_filter == "" || testcase_filter == "C7")   test_address_break_while_fifo_nonempty();
    if (testcase_filter == "" || testcase_filter == "C8")   test_address_break_while_wb_active();
    if (testcase_filter == "" || testcase_filter == "C9")   test_address_break_request_retained();
    if (testcase_filter == "" || testcase_filter == "C10")  test_no_resp_valid_when_fifo_empty();
    if (testcase_filter == "" || testcase_filter == "C11")  test_first_beat_not_cut();
    if (testcase_filter == "" || testcase_filter == "C12")  test_later_beats_cut_correctly();
    if (testcase_filter == "" || testcase_filter == "C13")  test_classic_incremental_received_later();
    if (testcase_filter == "" || testcase_filter == "C14")  test_burst_write_to_read_stops();
    if (testcase_filter == "" || testcase_filter == "C15")  test_burst_byte_enable_change_stops();
    if (testcase_filter == "" || testcase_filter == "C16")  test_burst_write_continuous_ack();
    if (testcase_filter == "" || testcase_filter == "L1")   test_fifo_full_latency();
    if (testcase_filter == "" || testcase_filter == "GAP")  test_fifo_full_with_req_gap();
    if (testcase_filter == "" || testcase_filter == "C17")  test_fifo_empty_midburst();
    if (testcase_filter == "" || testcase_filter == "C18")  test_midburst_break_with_sequential_after();
    if (testcase_filter == "" || testcase_filter == "C19")  test_icache_wrap_fill_behind_burst();
    if (testcase_filter == "" || testcase_filter == "C20")  test_jump_before_first_burst_ack();
    if (testcase_filter == "" || testcase_filter == "P6")   test_finish_no_extra_fifo_rd_en();
    if (testcase_filter == "" || testcase_filter == "E1")   test_classic_err_forwarded_and_continues();
    if (testcase_filter == "" || testcase_filter == "E2")   test_burst_err_aborts_and_continues();
    if (testcase_filter == "" || testcase_filter == "E3")   test_burst_finish_err_and_continues();
    if (testcase_filter == "" || testcase_filter == "E4")   test_burst_first_beat_err();
    if (testcase_filter == "" || testcase_filter == "E5")   test_burst_err_under_backpressure();

    if (errors == 0)
      $display("\nPASS: all ibex_wb_host_adapter tests passed");
    else
      $display("\nFAIL: %0d ibex_wb_host_adapter test errors", errors);
    $finish;
  end

endmodule
