// SPDX-License-Identifier: Apache-2.0
//
// Copyright 2026 Raul Schmidlin

/**
 * Ibex with Wishbone Backend
 *
 * This module wraps the Ibex RISC-V core and provides Wishbone interfaces
 * for both instruction and data memory via wb_backend adapters. The Ibex core's
 * native memory interfaces (instr_req/gnt/rvalid and data_req/gnt/rvalid) are
 * converted to Wishbone B4 interfaces.
 */

module ibex_wb
  import ibex_pkg::*;
#(
    parameter bit PMPEnable = 1'b0,
    parameter int unsigned PMPGranularity = 0,
    parameter int unsigned PMPNumRegions = 4,
    parameter int unsigned MHPMCounterNum = 0,
    parameter int unsigned MHPMCounterWidth = 40,
    parameter ibex_pkg::pmp_cfg_t PMPRstCfg[PMP_MAX_REGIONS] = ibex_pkg::PmpCfgRst,
    parameter logic [PMP_ADDR_MSB:0] PMPRstAddr[PMP_MAX_REGIONS] = ibex_pkg::PmpAddrRst,
    parameter ibex_pkg::pmp_mseccfg_t PMPRstMsecCfg = ibex_pkg::PmpMseccfgRst,
    parameter bit RV32E = 1'b0,
    parameter rv32m_e RV32M = RV32MFast,
    parameter rv32b_e RV32B = RV32BNone,
    parameter rv32zc_e RV32ZC = RV32ZcaZcbZcmp,
    parameter regfile_e RegFile = RegFileFF,
    parameter bit BranchTargetALU = 1'b0,
    parameter bit WritebackStage = 1'b0,
    parameter bit ICache = 1'b0,
    parameter bit ICacheECC = 1'b0,
    parameter bit BranchPredictor = 1'b0,
    parameter bit DbgTriggerEn = 1'b0,
    parameter int unsigned DbgHwBreakNum = 1,
    parameter bit SecureIbex = 1'b0,
    parameter int unsigned LockstepOffset = 1,
    parameter bit MemECC = SecureIbex,
    parameter int unsigned MemDataWidth = MemECC ? 32 + 7 : 32,
    parameter bit ICacheScramble = 1'b0,
    parameter int unsigned ICacheScrNumPrinceRoundsHalf = 2,
    parameter bit ICacheTweakInfection = SecureIbex,
    parameter lfsr_seed_t RndCnstLfsrSeed = RndCnstLfsrSeedDefault,
    parameter lfsr_perm_t RndCnstLfsrPerm = RndCnstLfsrPermDefault,
    parameter int unsigned DmBaseAddr = 32'h1A110000,
    parameter int unsigned DmAddrMask = 32'h00000FFF,
    parameter int unsigned DmHaltAddr = 32'h1A110800,
    parameter int unsigned DmExceptionAddr = 32'h1A110808,
    // Default seed and nonce for scrambling
    parameter logic [SCRAMBLE_KEY_W-1:0] RndCnstIbexKey = RndCnstIbexKeyDefault,
    parameter logic [SCRAMBLE_NONCE_W-1:0] RndCnstIbexNonce = RndCnstIbexNonceDefault,
    // mvendorid: encoding of manufacturer/provider
    // 0 indicates this field is not implemented. Ibex implementers may wish to set their
    // own JEDEC ID here.
    parameter logic [31:0] CsrMvendorId = 32'b0,
    // mimpid: encoding of processor implementation version
    // 0 indicates this field is not implemented. Ibex implementers may wish to indicate an
    // RTL/netlist version here using their own unique encoding (e.g. 32 bits of the git hash of the
    // implemented commit).
    parameter logic [31:0] CsrMimpId = 32'b0
) (
    input wire clk_i,
    input wire rst_ni,

    // Wishbone B4 Instruction Memory Interface
    output wire        instr_wb_cyc,
    output wire        instr_wb_stb,
    output wire        instr_wb_we,
    output wire [31:0] instr_wb_adr,
    output wire [31:0] instr_wb_dat_w,
    input  wire        instr_wb_ack,
    input  wire [31:0] instr_wb_dat_r,
    input  wire        instr_wb_err,
    output wire [ 3:0] instr_wb_sel,
    output wire [ 2:0] instr_wb_cti,
    output wire [ 1:0] instr_wb_bte,

    // Wishbone B4 Data Memory Interface
    output wire        data_wb_cyc,
    output wire        data_wb_stb,
    output wire        data_wb_we,
    output wire [31:0] data_wb_adr,
    output wire [31:0] data_wb_dat_w,
    input  wire        data_wb_ack,
    input  wire [31:0] data_wb_dat_r,
    input  wire        data_wb_err,
    output wire [ 3:0] data_wb_sel,
    output wire [ 2:0] data_wb_cti,
    output wire [ 1:0] data_wb_bte,

    // Configuration
    input wire [31:0] hart_id_i,
    input wire [31:0] boot_addr_i,

    // Interrupt inputs
    input wire        irq_software_i,
    input wire        irq_timer_i,
    input wire        irq_external_i,
    input wire [14:0] irq_fast_i,
    input wire        irq_nm_i,

    // Debug interface (optional)
    input  wire         debug_req_i,
    output wire [159:0] crash_dump_o,

    // Control signals
    input  wire [3:0] fetch_enable_i,
    output wire       alert_minor_o,
    output wire       alert_major_internal_o,
    output wire       alert_major_bus_o,
    output wire       core_sleep_o
);

  // Instruction memory interface signals
  wire        instr_req;
  wire        instr_gnt;
  wire        instr_rvalid;
  wire [31:0] instr_addr;
  wire [31:0] instr_rdata;

  // Data memory interface signals
  wire        data_req;
  wire        data_gnt;
  wire        data_rvalid;
  wire        data_we;
  wire [ 3:0] data_be;
  wire [31:0] data_addr;
  wire [31:0] data_wdata;
  wire [31:0] data_rdata;

  // Instruction backend adapter signals
  wire        instr_req_valid;
  wire [31:0] instr_req_addr;
  wire [ 3:0] instr_req_len;
  wire        instr_req_we;
  wire [31:0] instr_req_wdata;
  wire        instr_resp_valid;
  wire [31:0] instr_resp_rdata;

  // Data backend adapter signals
  wire        data_req_valid;
  wire [31:0] data_req_addr;
  wire [ 3:0] data_req_len;
  wire        data_req_we;
  wire [31:0] data_req_wdata;
  wire        data_resp_valid;
  wire [31:0] data_resp_rdata;


`ifdef RVFI
  // RISC-V Formal Interface, consumed by ibex_tracer (simulation only).
  // Enable with the RVFI define, e.g. `fusesoc run --target sim minsoc-rv --RVFI`.
  wire        rvfi_valid;
  wire [63:0] rvfi_order;
  wire [31:0] rvfi_insn;
  wire        rvfi_trap;
  wire        rvfi_halt;
  wire        rvfi_intr;
  wire [ 1:0] rvfi_mode;
  wire [ 1:0] rvfi_ixl;
  wire [ 4:0] rvfi_rs1_addr;
  wire [ 4:0] rvfi_rs2_addr;
  wire [ 4:0] rvfi_rs3_addr;
  wire [31:0] rvfi_rs1_rdata;
  wire [31:0] rvfi_rs2_rdata;
  wire [31:0] rvfi_rs3_rdata;
  wire [ 4:0] rvfi_rd_addr;
  wire [31:0] rvfi_rd_wdata;
  wire [31:0] rvfi_pc_rdata;
  wire [31:0] rvfi_pc_wdata;
  wire [31:0] rvfi_mem_addr;
  wire [ 3:0] rvfi_mem_rmask;
  wire [ 3:0] rvfi_mem_wmask;
  wire [31:0] rvfi_mem_rdata;
  wire [31:0] rvfi_mem_wdata;
  wire [31:0] rvfi_ext_pre_mip;
  wire [31:0] rvfi_ext_post_mip;
  wire        rvfi_ext_nmi;
  wire        rvfi_ext_nmi_int;
  wire        rvfi_ext_debug_req;
  wire        rvfi_ext_debug_mode;
  wire        rvfi_ext_rf_wr_suppress;
  wire [63:0] rvfi_ext_mcycle;
  wire [31:0] rvfi_ext_mhpmcounters [10];
  wire [31:0] rvfi_ext_mhpmcountersh [10];
  wire        rvfi_ext_ic_scr_key_valid;
  wire        rvfi_ext_irq_valid;
  wire        rvfi_ext_expanded_insn_valid;
  wire [15:0] rvfi_ext_expanded_insn;
  wire        rvfi_ext_expanded_insn_last;
`endif

  /*
	 * Ibex Core Instance
	 */
  ibex_top #(
      .PMPEnable(PMPEnable),
      .PMPGranularity(PMPGranularity),
      .PMPNumRegions(PMPNumRegions),
      .MHPMCounterNum(MHPMCounterNum),
      .MHPMCounterWidth(MHPMCounterWidth),
      .PMPRstCfg(PMPRstCfg),
      .PMPRstAddr(PMPRstAddr),
      .PMPRstMsecCfg(PMPRstMsecCfg),
      .RV32E(RV32E),
      .RV32M(RV32M),
      .RV32B(RV32B),
      .RV32ZC(RV32ZC),
      .RegFile(RegFile),
      .BranchTargetALU(BranchTargetALU),
      .WritebackStage(WritebackStage),
      .ICache(ICache),
      .ICacheECC(ICacheECC),
      .BranchPredictor(BranchPredictor),
      .DbgTriggerEn(DbgTriggerEn),
      .DbgHwBreakNum(DbgHwBreakNum),
      .SecureIbex(SecureIbex),
      .LockstepOffset(LockstepOffset),
      .MemECC(MemECC),
      .MemDataWidth(MemDataWidth),
      .ICacheScramble(ICacheScramble),
      .ICacheScrNumPrinceRoundsHalf(ICacheScrNumPrinceRoundsHalf),
      .ICacheTweakInfection(ICacheTweakInfection),
      .RndCnstLfsrSeed(RndCnstLfsrSeed),
      .RndCnstLfsrPerm(RndCnstLfsrPerm),
      .DmBaseAddr(DmBaseAddr),
      .DmAddrMask(DmAddrMask),
      .DmHaltAddr(DmHaltAddr),
      .DmExceptionAddr(DmExceptionAddr),
      // Default seed and nonce for scrambling
      .RndCnstIbexKey(RndCnstIbexKey),
      .RndCnstIbexNonce(RndCnstIbexNonce),
      // mvendorid: encoding of manufacturer/provider
      // 0 indicates this field is not implemented. Ibex implementers may wish to set their
      // own JEDEC ID here.
      .CsrMvendorId(CsrMvendorId),
      // mimpid: encoding of processor implementation version
      // 0 indicates this field is not implemented. Ibex implementers may wish to indicate an
      // RTL/netlist version here using their own unique encoding (e.g. 32 bits of the git hash of the
      // implemented commit).
      .CsrMimpId(CsrMimpId)
  ) ibex_top_i (
      // Clock and reset
      .clk_i (clk_i),
      .rst_ni(rst_ni),


      // enable all clock gates for testing
      .test_en_i(1'b0),
      .ram_cfg_icache_tag_i(12'h000),
      .ram_cfg_rsp_icache_tag_o(),
      .ram_cfg_icache_data_i(12'h000),
      .ram_cfg_rsp_icache_data_o(),

      // Configuration
      .hart_id_i  (hart_id_i),
      .boot_addr_i(boot_addr_i),

      // Instruction memory interface
      .instr_req_o(instr_req),
      .instr_gnt_i(instr_gnt),
      .instr_rvalid_i(instr_rvalid),
      .instr_addr_o(instr_addr),
      .instr_rdata_i(instr_rdata),
      .instr_rdata_intg_i(7'h00),
      .instr_err_i(instr_wb_err),

      // Data memory interface
      .data_req_o(data_req),
      .data_gnt_i(data_gnt),
      .data_rvalid_i(data_rvalid),
      .data_we_o(data_we),
      .data_be_o(data_be),
      .data_addr_o(data_addr),
      .data_wdata_o(data_wdata),
      .data_wdata_intg_o(),
      .data_rdata_i(data_rdata),
      .data_rdata_intg_i(7'h00),
      .data_err_i(data_wb_err),

      // Interrupt inputs
      .irq_software_i(irq_software_i),
      .irq_timer_i(irq_timer_i),
      .irq_external_i(irq_external_i),
      .irq_fast_i(irq_fast_i),
      .irq_nm_i(irq_nm_i),

      // Scrambling Interface
      .scramble_key_valid_i(1'b0),
      .scramble_key_i(0),
      .scramble_nonce_i(0),
      .scramble_req_o(),

      // Debug interface
      .debug_req_i(debug_req_i),
      .crash_dump_o(crash_dump_o),
      .double_fault_seen_o(),

      // CPU Control Signals
      .fetch_enable_i(fetch_enable_i),
      .alert_minor_o(alert_minor_o),
      .alert_major_internal_o(alert_major_internal_o),
      .alert_major_bus_o(alert_major_bus_o),
      .core_sleep_o(core_sleep_o),

      // DFT bypass controls
      .scan_rst_ni(1'b1),

`ifdef RVFI
      // RISC-V Formal Interface
      .rvfi_valid(rvfi_valid),
      .rvfi_order(rvfi_order),
      .rvfi_insn(rvfi_insn),
      .rvfi_trap(rvfi_trap),
      .rvfi_halt(rvfi_halt),
      .rvfi_intr(rvfi_intr),
      .rvfi_mode(rvfi_mode),
      .rvfi_ixl(rvfi_ixl),
      .rvfi_rs1_addr(rvfi_rs1_addr),
      .rvfi_rs2_addr(rvfi_rs2_addr),
      .rvfi_rs3_addr(rvfi_rs3_addr),
      .rvfi_rs1_rdata(rvfi_rs1_rdata),
      .rvfi_rs2_rdata(rvfi_rs2_rdata),
      .rvfi_rs3_rdata(rvfi_rs3_rdata),
      .rvfi_rd_addr(rvfi_rd_addr),
      .rvfi_rd_wdata(rvfi_rd_wdata),
      .rvfi_pc_rdata(rvfi_pc_rdata),
      .rvfi_pc_wdata(rvfi_pc_wdata),
      .rvfi_mem_addr(rvfi_mem_addr),
      .rvfi_mem_rmask(rvfi_mem_rmask),
      .rvfi_mem_wmask(rvfi_mem_wmask),
      .rvfi_mem_rdata(rvfi_mem_rdata),
      .rvfi_mem_wdata(rvfi_mem_wdata),
      .rvfi_ext_pre_mip(rvfi_ext_pre_mip),
      .rvfi_ext_post_mip(rvfi_ext_post_mip),
      .rvfi_ext_nmi(rvfi_ext_nmi),
      .rvfi_ext_nmi_int(rvfi_ext_nmi_int),
      .rvfi_ext_debug_req(rvfi_ext_debug_req),
      .rvfi_ext_debug_mode(rvfi_ext_debug_mode),
      .rvfi_ext_rf_wr_suppress(rvfi_ext_rf_wr_suppress),
      .rvfi_ext_mcycle(rvfi_ext_mcycle),
      .rvfi_ext_mhpmcounters(rvfi_ext_mhpmcounters),
      .rvfi_ext_mhpmcountersh(rvfi_ext_mhpmcountersh),
      .rvfi_ext_ic_scr_key_valid(rvfi_ext_ic_scr_key_valid),
      .rvfi_ext_irq_valid(rvfi_ext_irq_valid),
      .rvfi_ext_expanded_insn_valid(rvfi_ext_expanded_insn_valid),
      .rvfi_ext_expanded_insn(rvfi_ext_expanded_insn),
      .rvfi_ext_expanded_insn_last(rvfi_ext_expanded_insn_last),
`endif

      // Lockstep signals (not used in this wrapper)
      .lockstep_cmp_en_o(),

      // Shadow core outputs (not used in this wrapper)
      .data_req_shadow_o(),
      .data_we_shadow_o(),
      .data_be_shadow_o(),
      .data_addr_shadow_o(),
      .data_wdata_shadow_o(),
      .data_wdata_intg_shadow_o(),

      // Shadow core instruction interface outputs
      .instr_req_shadow_o (),
      .instr_addr_shadow_o()
  );

`ifdef RVFI
  /*
	 * Instruction tracer (simulation only): logs every retired instruction,
	 * including those served from the I-cache, to trace_core_<hart_id>.log.
	 * Runtime control: +ibex_tracer_enable=0, +ibex_tracer_file_base=<name>.
	 */
  ibex_tracer u_ibex_tracer (
      .clk_i (clk_i),
      .rst_ni(rst_ni),

      .hart_id_i(hart_id_i),

      .rvfi_valid(rvfi_valid),
      .rvfi_order(rvfi_order),
      .rvfi_insn(rvfi_insn),
      .rvfi_trap(rvfi_trap),
      .rvfi_halt(rvfi_halt),
      .rvfi_intr(rvfi_intr),
      .rvfi_mode(rvfi_mode),
      .rvfi_ixl(rvfi_ixl),
      .rvfi_rs1_addr(rvfi_rs1_addr),
      .rvfi_rs2_addr(rvfi_rs2_addr),
      .rvfi_rs3_addr(rvfi_rs3_addr),
      .rvfi_rs1_rdata(rvfi_rs1_rdata),
      .rvfi_rs2_rdata(rvfi_rs2_rdata),
      .rvfi_rs3_rdata(rvfi_rs3_rdata),
      .rvfi_rd_addr(rvfi_rd_addr),
      .rvfi_rd_wdata(rvfi_rd_wdata),
      .rvfi_pc_rdata(rvfi_pc_rdata),
      .rvfi_pc_wdata(rvfi_pc_wdata),
      .rvfi_mem_addr(rvfi_mem_addr),
      .rvfi_mem_rmask(rvfi_mem_rmask),
      .rvfi_mem_wmask(rvfi_mem_wmask),
      .rvfi_mem_rdata(rvfi_mem_rdata),
      .rvfi_mem_wdata(rvfi_mem_wdata),
      .rvfi_ext_expanded_insn_valid(rvfi_ext_expanded_insn_valid),
      .rvfi_ext_expanded_insn(rvfi_ext_expanded_insn)
  );
`endif

  /*
	 * Instruction Memory Interface to Request/Response Adapter
	 *
	 * Converts Ibex's handshake-based instruction interface to a simple
	 * request/response protocol for the wb_backend.
	 */

  assign instr_rvalid    = instr_resp_valid;
  assign instr_rdata     = instr_resp_rdata;

  assign instr_req_valid = instr_req;
  assign instr_req_addr  = instr_addr;
  assign instr_req_we    = 1'b0;  // Instructions are always reads
  assign instr_req_wdata = 32'b0;

  /*
	 * Data Memory Interface to Request/Response Adapter
	 *
	 * Converts Ibex's handshake-based data interface to a simple
	 * request/response protocol for the wb_backend.
	 */

  assign data_rvalid     = data_resp_valid;
  assign data_rdata      = data_resp_rdata;

  assign data_req_valid  = data_req;
  assign data_req_addr   = data_addr;
  assign data_req_we     = data_we;
  assign data_req_wdata  = data_wdata;

  /*
	 * Instruction Wishbone Backend Adapter Instance
	 */
  ibex_wb_host_adapter instr_wb_adapter_i (
      .clk(clk_i),
      .rst(~rst_ni),
      .req_valid(instr_req_valid),
      .req_addr(instr_req_addr),
      .req_we(instr_req_we),
      .req_wdata(instr_req_wdata),
      .req_be(4'hF),
      .gnt(instr_gnt),
      .resp_valid(instr_resp_valid),
      .resp_rdata(instr_resp_rdata),
      .resp_err(),
      .wb_cyc(instr_wb_cyc),
      .wb_stb(instr_wb_stb),
      .wb_we(instr_wb_we),
      .wb_adr(instr_wb_adr),
      .wb_dat_w(instr_wb_dat_w),
      .wb_ack(instr_wb_ack),
      .wb_err(instr_wb_err),
      .wb_dat_r(instr_wb_dat_r),
      .wb_sel(instr_wb_sel),
      .wb_cti(instr_wb_cti),
      .wb_bte(instr_wb_bte)
  );

  /*
	 * Data Wishbone Backend Adapter Instance
	 */
  ibex_wb_host_adapter data_wb_adapter_i (
      .clk(clk_i),
      .rst(~rst_ni),
      .req_valid(data_req_valid),
      .req_addr(data_req_addr),
      .req_we(data_req_we),
      .req_wdata(data_req_wdata),
      .req_be(data_be),
      .gnt(data_gnt),
      .resp_valid(data_resp_valid),
      .resp_rdata(data_resp_rdata),
      .resp_err(),
      .wb_cyc(data_wb_cyc),
      .wb_stb(data_wb_stb),
      .wb_we(data_wb_we),
      .wb_adr(data_wb_adr),
      .wb_dat_w(data_wb_dat_w),
      .wb_ack(data_wb_ack),
      .wb_err(data_wb_err),
      .wb_dat_r(data_wb_dat_r),
      .wb_sel(data_wb_sel),
      .wb_cti(data_wb_cti),
      .wb_bte(data_wb_bte)
  );

endmodule
