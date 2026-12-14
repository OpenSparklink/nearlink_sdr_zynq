// SPDX-License-Identifier: AGPL-3.0-only

//! G connection loops and ordered upper-layer notifications.
use super::g_engine::{Context, a, service, trace, upper, wire_len};
use core::ptr::{self, addr_of, addr_of_mut};
impl Context {
    pub unsafe fn control_record(&self, out: &a::sle_link_rx_out_t) {
        unsafe {
            let c = &out.ctrl;
            if c.present != 0 {
                trace!(
                    self,
                    c"ll_ctrl",
                    c",\"k\":%lld,\"opcode\":%u,\"len\":%u,\"action\":\"%s\",\"queue_error\":%d",
                    c.k,
                    u32::from(c.opcode),
                    u32::from(c.len),
                    a::sle_ll_proc_action_name(c.action),
                    c.queue_error
                );
            }
        }
    }
}
unsafe fn pl_connection(cx: &Context, p: *const a::sle_access_plan_t) -> i32 {
    unsafe {
        let g = cx.g;
        let services = (*g).services;
        let mut schedule = a::sle_conn_sched_t::default();
        if (*services).pl_event.is_none()
            || a::sle_conn_sched_init(&mut schedule, (*p).req_sync_ns, addr_of!((*g).peer.txi)) != 0
        {
            (*g).reason = c"pl_connection_config".as_ptr();
            return -1;
        }
        let link = a::calloc(1, core::mem::size_of::<a::sle_link_t>() as _).cast::<a::sle_link_t>();
        if link.is_null() {
            (*g).reason = c"allocation_failed".as_ptr();
            return -1;
        }
        a::sle_link_init(link, 0, &schedule, (*g).peer.txi.first_crc_init);
        a::sle_ll_proc_init(addr_of_mut!((*link).proc_), 0);
        let mut result = -1;
        let e =
            a::sle_link_set_reply_profile_backend(link, addr_of!((*g).peer.txi), (*g).cfg.backend);
        if e != 0 {
            (*g).reason = a::sle_reply_admission_name(e);
            a::free(link.cast());
            return -1;
        }
        (*g).connecting = 1;
        (*g).connected_ns = 0;
        (*g).last_peer_ns = 0;
        (*g).valid_received = 0;
        (*g).deadline = cx.mono() + i64::from((*g).cfg.connect_seconds) * 1_000_000_000;
        upper!(cx, begin, link);
        while cx.live() {
            if cx.mono() >= (*g).deadline {
                (*g).reason = c"connect_time_budget".as_ptr();
                break;
            }
            if upper!(cx, pre_event, link, (*g).valid_received) != 0 {
                break;
            }
            let mut plan = a::sle_link_tx_t::default();
            let mut tx = a::sle_link_tx_t::default();
            if a::sle_link_event_prepare(link, 0, 0, &mut plan) != 0 {
                (*g).reason = c"link_down".as_ptr();
                break;
            }
            if (*link).local_order == 0 {
                tx = plan;
                if a::sle_link_first_tx_prepare(link, &mut tx) != 0 {
                    (*g).reason = c"first_prepare".as_ptr();
                    break;
                }
            } else if a::sle_link_lmac_second_prepare(link, &mut tx) != 0 {
                (*g).reason = c"second_prepare_or_budget".as_ptr();
                break;
            }
            let mut rd = a::sle_link_direction_t::default();
            a::sle_link_direction(link, 0, &mut rd);
            if (*link).local_order == 0 {
                let mut tail = 0;
                if a::sle_reply_frame_budget_backend(
                    addr_of!((*link).reply_profile),
                    (*link).reply_backend,
                    wire_len(&tx),
                    tx.empty.into(),
                    rd.pdu_max.into(),
                    0,
                    ptr::null_mut(),
                    &mut tail,
                ) != 0
                    || a::sle_link_tx_authorize(
                        link,
                        &tx,
                        a::sle_samples_to_ns(cx.now(), 4_000_000),
                        tx.ev.t_ns - 10000,
                        tx.ev.t_ns - 10000 + tail,
                    ) != 0
                {
                    (*g).reason = c"first_authorization_or_budget".as_ptr();
                    break;
                }
            } else if a::sle_link_reply_frame_budget(
                link,
                rd.pdu_max.into(),
                0,
                wire_len(&tx),
                tx.empty.into(),
            ) != 0
            {
                (*g).reason = c"protected_reply_budget".as_ptr();
                break;
            }
            let mut facts = a::sle_ll_g_event_result::default();
            if service!(cx, pl_event, link, &tx, &mut facts) != 0 {
                break;
            }
            (*g).events += 1;
            if facts.prepare_late != 0 {
                if facts.played != 0 || facts.kind != 0 {
                    (*g).reason = c"prepare_skip_inconsistent".as_ptr();
                    break;
                }
                a::sle_link_event_cancel(link);
            } else if (*link).local_order == 0
                && (facts.played == 0 || a::sle_link_tx_complete(link, &tx) != 0)
            {
                (*g).reason = c"first_completion_identity".as_ptr();
                break;
            }
            let rx = a::sle_link_rx_t {
                kind: facts.kind,
                lmac_valid: facts.lmac_valid,
                lmac_bits: facts.lmac_bits,
                lmac_acked: facts.lmac_acked,
                empty: facts.peer.conn_empty,
                sn: facts.peer.conn_sn,
                nesn: facts.peer.conn_nesn,
                flow: facts.peer.conn_flow,
                ptype: facts.peer.conn_pkt_type,
                data: if facts.peer.payload_len != 0 {
                    facts.peer.payload.as_ptr()
                } else {
                    ptr::null()
                },
                len: facts.peer.payload_len,
            };
            let mut out = a::sle_link_rx_out_t::default();
            a::sle_link_on_rx(link, &rx, &mut out);
            cx.control_record(&out);
            if (*link).local_order == 1
                && facts.played != 0
                && a::sle_link_lmac_second_complete(link, &tx, &out) != 0
            {
                (*g).reason = c"second_model_or_completion_identity".as_ptr();
                break;
            }
            if facts.kind >= 2 {
                (*link).last_valid_ns = facts.anchor_ns;
                (*g).received += 1;
            } else {
                (*g).misses += 1;
            }
            if facts.kind == 3 {
                if (*g).valid_received == 0 {
                    (*g).connected_ns = facts.anchor_ns;
                    upper!(cx, on_link_up, link, facts.anchor_ns, plan.k);
                }
                (*g).last_peer_ns = facts.anchor_ns;
                (*g).valid_received += 1;
                if let Some(cb) = (*g).upper.on_peer_frame {
                    cb((*g).upper.ctx, (*g).valid_received);
                }
            }
            if out.deliver != 0 && out.len != 0 && out.ptype == 0 {
                upper!(
                    cx,
                    on_deliver,
                    link,
                    out.ptype,
                    out.data,
                    usize::from(out.len)
                );
            }
            trace!(
                cx,
                c"pl_event",
                c",\"k\":%lld,\"order\":%u,\"played\":%d,\"rx_kind\":%u,\"acked\":%u,\"n_tx\":%u",
                plan.k,
                (*link).local_order,
                facts.played,
                facts.kind,
                u32::from(out.acked),
                (*link).n_tx
            );
            if (*g).cfg.event0_only != 0 {
                result = if plan.k == 0
                    && facts.played != 0
                    && facts.kind == 3
                    && ((*link).local_order == 0
                        || (tx.empty != 0 && facts.flipped != 0 && rx.empty == 0 && rx.len == 19))
                {
                    0
                } else {
                    -1
                };
                (*g).reason = if result == 0 {
                    c"event0_complete".as_ptr()
                } else {
                    c"event0_failed".as_ptr()
                };
                break;
            }
            if a::sle_link_is_down(link) != 0 {
                (*g).reason = c"peer_disconnect_or_bad_control".as_ptr();
                break;
            }
            a::sle_link_get_schedule(link, &mut schedule);
            if (*g).valid_received > 1
                && (*g).cfg.witness_diag == 0
                && upper!(
                    cx,
                    accepted,
                    (*g).connected_ns,
                    (*g).last_peer_ns,
                    a::sle_samples_to_ns(cx.now(), 4_000_000),
                    i64::from(schedule.timeout_ms) * 1_000_000,
                    (*g).valid_received
                ) != 0
            {
                result = 0;
                break;
            }
        }
        a::sle_link_event_cancel(link);
        if service!(cx, stop_radio) != 0 {
            (*g).cleanup_failed = 1;
            result = -1;
        }
        upper!(cx, terminal, link, result);
        a::free(link.cast());
        result
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_ll_g_connection_with_calls(
    g: *mut a::sle_ll_g,
    p: *const a::sle_access_plan_t,
    calls: *const a::sle_ll_g_calls,
) -> i32 {
    unsafe { pl_connection(&Context::new(g, calls), p) }
}
