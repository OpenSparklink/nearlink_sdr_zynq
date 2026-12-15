// SPDX-License-Identifier: AGPL-3.0-only
// LMAC RX_ONLY connection installation/clear mailbox. CPU owns the immutable
// CONTEXT; source owns the live LMAC state. The CPU serializes INSTALL/CLEAR
// requests and holds their bundle until the matching toggle ACK. CLEAR may
// queue behind INSTALL, so a fast clear cannot erase an unseen request.
// source_quiet includes parser/copy drain, every held FRAME and RESULT. An
// absent source clock cannot acknowledge CLEAR or release the CONTEXT pin.
module sle_io_rx_owner #(
    parameter SECURITY = 0,
    parameter RESIDENT = 0,
    parameter CONTEXT_CDC = 0,
    parameter DIRECT_SECURITY_HOLD = 0
) (
    input wire erase_cpu,
    erase_src,
    input wire switch_cpu,
    switch_installed_cpu,
    switch_secure_cpu,
    input wire [63:0] switch_connection_cpu,
    input wire switch_src,
    output reg switch_pending_src,
    input wire [63:0] switch_connection_src,
    switch_epoch_src,
    input wire [720:0] switch_security_src,
    input wire cpu_clk,
    cpu_resetn,
    input wire context_valid_cpu,
    clear_cpu,
    input wire [63:0] connection_cpu,
    epoch_cpu,
    input wire initial_sn_cpu,
    initial_nesn_cpu,
    input wire retain_start_cpu,
    input wire [77:0] plain_seed_cpu,
    // Immutable SECURITY bundle, held through source installation and clear:
    // rx/tx key [127:0]/[255:128], IV [319:256]/[383:320],
    // counters [422:384]/[461:423], directions [462]/[463], ref [559:464],
    // session [623:560], epoch [687:624], profile [719:688], secure [720].
    input wire [720:0] security_cpu,
    output wire hold_cpu,
    output wire ready_cpu,
    input wire source_clk,
    source_resetn,
    input wire [79:0] source_counters,
    input wire source_tx_pending,
    input wire source_quiet,
    source_closed,
    source_ready,
    source_frozen,
    output reg enable_src,
    reset_src,
    install_src,
    output reg [63:0] connection_src,
    epoch_src,
    output reg initial_sn_src,
    initial_nesn_src,
    output reg [720:0] security_src,
    output wire destroy_src,
    fence_src,
    // With CONTEXT_CDC=1 the historical source_* ports are q-domain ports.
    // CPU, q and public-context bridge must share the same GLOBAL reset.
    input wire bidirectional_cpu,
    output reg bidirectional_src,
    output wire context_request,
    input wire context_request_ready,
    output reg [1:0] context_op,
    output reg [129:0] context_bundle,
    input wire context_ack_valid,
    output wire context_ack_ready,
    input wire [1:0] context_ack_error,
    output reg [1:0] context_error_src,
    output reg failed_cpu
);
  localparam [1:0] C_IDLE = 0, C_INSTALL = 1, C_ACTIVE = 2, C_CLEAR = 3;
  localparam [3:0] S_IDLE = 0, S_RESET = 1, S_INSTALL = 2, S_FENCE = 3, S_DRAIN = 4, S_APPLY = 5, S_CHECK = 6,
        S_CONTEXT_SEND = 7, S_CONTEXT_WAIT = 8, S_CONTEXT_ERROR = 9;
  localparam [1:0] OP_FENCE = 0, OP_INSTALL = 1, OP_DESTROY = 2, OP_RELEASE = 3;
  reg [1:0] cpu_state;
  reg [3:0] source_state;
  reg bidirectional_hold;
  // Last source-acknowledged context, retained if q INSTALL is interrupted.
  reg [129:0] public_context_q;
  assign context_request   = CONTEXT_CDC && source_state == S_CONTEXT_SEND;
  assign context_ack_ready = CONTEXT_CDC && source_state == S_CONTEXT_WAIT;
  reg clear_src, upgrade_allowed_src;
  reg request_cpu, command_clear_cpu, command_upgrade_cpu, upgrade_src, clear_pending, cleared;
  reg [130:0] bundle_cpu;
  reg [77:0] plain_seed_hold;
  reg [720:0] secret_cpu;
  reg secret_valid_cpu;
  wire [720:0] active_secret_cpu = DIRECT_SECURITY_HOLD ?
      (secret_valid_cpu ? {1'b1, security_cpu[719:0]} : 721'd0) : secret_cpu;
  (* ASYNC_REG = "TRUE" *) reg [1:0] request_sync_src, ack_sync_cpu;
  reg ack_src, success_src, active_cpu;
  assign hold_cpu = cpu_state != C_IDLE || (context_valid_cpu && !cleared);
  wire upgrade_pending = SECURITY && context_valid_cpu && security_cpu[720] && !secret_valid_cpu;
  assign ready_cpu = cpu_state == C_ACTIVE && active_cpu && !clear_cpu && !clear_pending && !upgrade_pending;
  wire upgrade_valid_src = enable_src && !security_src[720] && active_secret_cpu[720] &&
        bundle_cpu[63:0] == connection_src && (!source_tx_pending || bundle_cpu[130]) &&
        source_counters == {1'b0, active_secret_cpu[461:423], 1'b0, active_secret_cpu[422:384]};
  wire clear_requested = clear_cpu || clear_pending;
  wire install_context = context_valid_cpu && !cleared;
  wire try_upgrade = upgrade_pending && active_cpu && !failed_cpu;
  wire same_connection = connection_cpu == bundle_cpu[63:0];
  wire acknowledged = ack_sync_cpu[1] == request_cpu;
  wire load_secret = !clear_requested && ((cpu_state == C_IDLE && install_context) ||
      (cpu_state == C_ACTIVE && try_upgrade && same_connection));
  wire discard_secret = acknowledged && (cpu_state == C_CLEAR ||
      (cpu_state == C_INSTALL && !clear_requested && !success_src));
  if (DIRECT_SECURITY_HOLD) begin : direct_security
    // The installer retains the data until the owner has drained and cleared.
    always @(posedge cpu_clk or negedge cpu_resetn) begin
      if (!cpu_resetn) secret_valid_cpu <= 0;
      else if (RESIDENT && erase_cpu) secret_valid_cpu <= 0;
      else if (RESIDENT && switch_cpu) secret_valid_cpu <= switch_secure_cpu;
      else if (discard_secret) secret_valid_cpu <= 0;
      else if (load_secret) secret_valid_cpu <= SECURITY && security_cpu[720];
    end
    always @* secret_cpu = active_secret_cpu;
  end else begin : buffered_security
    always @(posedge cpu_clk or negedge cpu_resetn) begin
      if (!cpu_resetn) secret_cpu <= 0;
      else if (discard_secret) secret_cpu <= 0;
      else if (load_secret) secret_cpu <= SECURITY ? security_cpu : 721'd0;
    end
    always @* secret_valid_cpu = secret_cpu[720];
  end
  // Tell private consumers to drain BEFORE waiting for source_quiet. A
  // stopped source clock cannot acknowledge erasure or free the CPU pin.
  assign fence_src   = source_state != S_IDLE;
  assign destroy_src = SECURITY && clear_src && fence_src;
  always @(posedge cpu_clk or negedge cpu_resetn) begin
    if (!cpu_resetn) begin
      cpu_state <= C_IDLE;
      request_cpu <= 0;
      command_clear_cpu <= 0;
      command_upgrade_cpu <= 0;
      clear_pending <= 0;
      cleared <= 0;
      bundle_cpu <= 0;
      plain_seed_hold <= 0;
      bidirectional_hold <= 0;
      ack_sync_cpu <= 0;
      active_cpu <= 0;
      failed_cpu <= 0;
    end else begin
      ack_sync_cpu <= {ack_sync_cpu[0], ack_src};
      if (clear_cpu || clear_pending || !security_cpu[720] || !context_valid_cpu) failed_cpu <= 0;
      if (clear_cpu) clear_pending <= 1;
      if (!context_valid_cpu && cpu_state == C_IDLE) cleared <= 0;
      if (RESIDENT && erase_cpu) begin
        cpu_state <= C_IDLE;
        cleared <= 1;
        active_cpu <= 0;
        bundle_cpu <= 0;
      end else if (RESIDENT && switch_cpu) begin
        cpu_state <= switch_installed_cpu ? C_ACTIVE : C_IDLE;
        active_cpu <= switch_installed_cpu;
        cleared <= 0;
        failed_cpu <= 0;
        bundle_cpu[63:0] <= switch_connection_cpu;
      end else
        case (cpu_state)
        C_IDLE: begin
          if (clear_requested) begin
            command_clear_cpu <= 1;
            request_cpu <= ~request_cpu;
            clear_pending <= 0;
            cpu_state <= C_CLEAR;
          end else if (install_context) begin
            failed_cpu <= 0;
              bundle_cpu <= {1'b0, epoch_cpu, initial_nesn_cpu, initial_sn_cpu, connection_cpu};
              plain_seed_hold <= SECURITY ? plain_seed_cpu : 78'd0;
            bidirectional_hold <= CONTEXT_CDC ? bidirectional_cpu : 1'b0;
            command_clear_cpu <= 0;
            command_upgrade_cpu <= 0;
            request_cpu <= ~request_cpu;
            cpu_state <= C_INSTALL;
          end
        end
        C_INSTALL:
        if (acknowledged) begin
          active_cpu <= success_src;
          if (clear_requested) begin
            command_clear_cpu <= 1;
            request_cpu <= ~request_cpu;
            clear_pending <= 0;
            cpu_state <= C_CLEAR;
          end else begin
            if (!success_src) begin
              // A rejected upgrade leaves the installed plaintext owner live.
              active_cpu <= command_upgrade_cpu;
              command_upgrade_cpu <= 0;
              failed_cpu <= 1;
            end
            cpu_state <= C_ACTIVE;
          end
        end
        C_ACTIVE:
        if (clear_requested) begin
          active_cpu <= 0;
          command_clear_cpu <= 1;
          request_cpu <= ~request_cpu;
          clear_pending <= 0;
          cpu_state <= C_CLEAR;
        end else if (try_upgrade) begin
          if (!same_connection) failed_cpu <= 1;
          else begin
            active_cpu <= 0;
              // Hold the CPU's verified last-plaintext exception with the request.
              bundle_cpu[130] <= retain_start_cpu;
            command_upgrade_cpu <= 1;
            command_clear_cpu <= 0;
            request_cpu <= ~request_cpu;
            cpu_state <= C_INSTALL;
          end
        end
        C_CLEAR:
        if (acknowledged) begin
          active_cpu <= 0;
          failed_cpu <= 0;
          cleared <= 1;
          bundle_cpu <= 0;
          clear_pending <= 0;
          cpu_state <= C_IDLE;
        end
      endcase
    end
  end
  always @(posedge source_clk or negedge source_resetn) begin
    if (!source_resetn) begin
      context_op <= OP_FENCE;
      context_bundle <= 0;
      public_context_q <= 0;
      context_error_src <= 0;
      bidirectional_src <= 0;
      request_sync_src <= 0;
      source_state <= S_IDLE;
      clear_src <= 0;
      upgrade_allowed_src <= 0;
      upgrade_src <= 0;
      ack_src <= 0;
      success_src <= 0;
      enable_src <= 0;
      reset_src <= 1;
      install_src <= 0;
      connection_src <= 0;
      epoch_src <= 0;
      initial_sn_src <= 0;
      initial_nesn_src <= 0;
      security_src <= 0;
      switch_pending_src <= 0;
    end else begin
      switch_pending_src <= RESIDENT && switch_src && !erase_src;
      request_sync_src <= {request_sync_src[0], request_cpu};
      case (source_state)
        S_IDLE:
        if (request_sync_src[1] != ack_src) begin
          success_src <= 0;
          if (!command_clear_cpu && (source_frozen || (enable_src && !command_upgrade_cpu)))
            ack_src <= request_sync_src[1];
          else begin
            clear_src   <= command_clear_cpu;
            upgrade_src <= command_upgrade_cpu && !command_clear_cpu;
            if (CONTEXT_CDC) begin
              context_error_src <= 0;
              context_op <= command_clear_cpu ? OP_DESTROY : OP_FENCE;
              context_bundle <= (enable_src || command_clear_cpu) ? public_context_q :
                                {bundle_cpu[129:66], bundle_cpu[63:0], active_secret_cpu[720], bidirectional_hold};
              source_state <= S_CONTEXT_SEND;
            end else source_state <= S_FENCE;
          end
        end
        S_CONTEXT_SEND: if (context_request_ready) source_state <= S_CONTEXT_WAIT;
        S_CONTEXT_WAIT:
        if (context_ack_valid) begin
          context_error_src <= context_ack_error;
          if (context_ack_error != 0) begin
            // INSTALL/FENCE failure returns failure to CPU while
            // preserving its pin/fence. A subsequent CLEAR can
            // revoke the last acknowledged public identity.
            if (context_op != OP_DESTROY) ack_src <= request_sync_src[1];
            source_state <= S_CONTEXT_ERROR;
          end else if (context_op == OP_FENCE || context_op == OP_DESTROY) begin
            if (context_op == OP_DESTROY) public_context_q <= 0;
            source_state <= S_FENCE;
          end else begin
            if (context_op == OP_INSTALL) public_context_q <= context_bundle;
            success_src <= context_op == OP_INSTALL && !source_frozen;
            ack_src <= request_sync_src[1];
            if (context_op == OP_INSTALL && source_frozen) begin
              context_error_src <= 2'd2;
              source_state <= S_CONTEXT_ERROR;
            end else source_state <= S_IDLE;
          end
        end
        S_CONTEXT_ERROR: begin
          // Do not require a mailbox reset for operational recovery.
          // A failed DESTROY itself remains pinned with its error.
          if (request_sync_src[1] != ack_src && command_clear_cpu && !clear_src) begin
            clear_src <= 1;
            upgrade_src <= 0;
            context_op <= OP_DESTROY;
            context_bundle <= public_context_q;
            context_error_src <= 0;
            source_state <= S_CONTEXT_SEND;
          end
        end
        // Finish outstanding reservation handshakes with parser
        // admission closed before sampling its registered drain.
        S_FENCE: if (source_closed) source_state <= S_DRAIN;
        S_DRAIN: if (source_closed && source_quiet) source_state <= S_CHECK;
        S_CHECK: begin
          upgrade_allowed_src <= upgrade_valid_src;
          source_state <= S_APPLY;
        end
        // The fence remains asserted. Live quiet only feeds the small
        // state register, never the wide SECURITY bundle's enable.
        S_APPLY: begin
          if (clear_src) begin
            enable_src <= 0;
            reset_src <= 1;
            install_src <= 0;
            success_src <= 1;
            ack_src <= request_sync_src[1];
            source_state <= S_IDLE;
          end else if (source_frozen || (upgrade_src && !upgrade_allowed_src)) begin
            if (CONTEXT_CDC && enable_src) begin
              context_op   <= OP_RELEASE;
              source_state <= S_CONTEXT_SEND;
            end else begin
              ack_src <= request_sync_src[1];
              source_state <= S_IDLE;
            end
          end else begin
            reset_src <= !upgrade_src;
            source_state <= S_RESET;
          end
        end
        S_RESET: begin
          reset_src <= 0;
          enable_src <= 1;
          install_src <= !upgrade_src;
          source_state <= S_INSTALL;
        end
        S_INSTALL:
        if (source_ready || source_frozen) begin
          install_src <= 0;
          if (CONTEXT_CDC && source_ready && !source_frozen) begin
            context_op <= OP_INSTALL;
            context_bundle <= {epoch_src, connection_src, security_src[720], bidirectional_src};
            source_state <= S_CONTEXT_SEND;
          end else if (CONTEXT_CDC) begin
            context_error_src <= 2'd2;
            ack_src <= request_sync_src[1];
            source_state <= S_CONTEXT_ERROR;
          end else begin
            success_src <= source_ready && !source_frozen;
            ack_src <= request_sync_src[1];
            source_state <= S_IDLE;
          end
        end
      endcase
      if (RESIDENT && erase_src) begin
        connection_src <= 0;
        security_src <= 0;
        enable_src <= 0;
        install_src <= 0;
        reset_src <= 0;
      end else if (switch_pending_src) begin
        // The mailbox holds the remaining fields until the binding ACK.
        // Admission and INSTALL stay fenced through this second edge.
        epoch_src <= switch_epoch_src;
        security_src[719:688] <= switch_security_src[719:688];
        security_src[623:0] <= switch_security_src[623:0];
      end else if (RESIDENT && switch_src) begin
        // Take over the prefetched identity before installing private data.
        connection_src <= switch_connection_src;
        security_src[720] <= switch_security_src[720];
        security_src[687:624] <= switch_security_src[687:624];
        enable_src <= |switch_connection_src;
        reset_src <= 0;
        install_src <= 0;
      end else if (source_state == S_APPLY && (clear_src || (!source_frozen && (!upgrade_src || upgrade_allowed_src)))) begin
        if (!upgrade_src || clear_src)
          {epoch_src, initial_nesn_src, initial_sn_src, connection_src} <= clear_src ? 130'd0 : bundle_cpu[129:0];
        security_src <= clear_src ? 721'd0 : active_secret_cpu[720] ? active_secret_cpu :
                                       {259'd0, plain_seed_hold, 384'd0};
        if (CONTEXT_CDC) bidirectional_src <= clear_src ? 1'b0 : bidirectional_hold;
      end
    end
  end
endmodule
