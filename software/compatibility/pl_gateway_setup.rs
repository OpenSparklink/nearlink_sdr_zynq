// SPDX-License-Identifier: AGPL-3.0-only

//! Build and validate the PL gateway profile and access request.
use crate::{iio::sle_iio_now_ns, pl_gateway_cli::w1};
use core::{ffi::CStr, mem::MaybeUninit, ptr};
use sle_crypto::{pl_gateway_abi as a, runtime_abi as os};

static mut CHECK: MaybeUninit<a::sle_link_t> = MaybeUninit::zeroed();

pub(super) unsafe fn prepare(p: *mut a::pl_g_app, opt: &a::pl_g_options) -> bool {
    unsafe {
        let g = &raw mut (*p).g;
        if a::radio_peer_init(
            &raw mut (*g).peer,
            opt.local.as_ptr(),
            opt.server.as_ptr(),
            opt.lid,
            opt.crc,
            opt.slot,
        ) != 0
        {
            return false;
        }
        (*g).peer.txi.start_offset_us = a::SLE_ACCESS_START_US;
        if a::sle_access_standard_profile(&raw mut (*g).peer, a::SLE_ACCESS_STD_GAP_US as u16) != 0
        {
            return false;
        }
        let mut cfg = a::sle_access_profile_config {
            indication: (*g).peer.txi,
            backend: opt.backend,
            g_to_t_max: opt.g_to_t_max as _,
            t_to_g_max: opt.t_to_g_max as _,
            response_delay_us: a::PROFILE_RESPONSE_DELAY_US,
        };
        cfg.indication.first_second = opt.order as _;
        cfg.indication.first_frame_type = opt.connection_format as u8;
        cfg.indication.second_frame_type = opt.connection_format as u8;
        if opt.connection_format == 1 {
            cfg.indication.first_pilot = if opt.ft2_pilot4 != 0 { 0 } else { 2 };
            cfg.indication.second_pilot = cfg.indication.first_pilot;
        }
        cfg.indication.first_bw = opt.connection_bw as u8;
        cfg.indication.second_bw = opt.connection_bw as u8;
        cfg.indication.intra_event_gap_us = opt.ifs_us as _;
        cfg.indication.inter_event_gap_us = opt.inter_us as _;
        cfg.indication.event_period_slots = opt.event_period as _;
        cfg.indication.group_period_slots = opt.group_period as _;
        cfg.indication.start_offset_us = opt.start_us as _;
        cfg.indication.timeout_10ms = opt.timeout_10ms as _;
        if !opt.hop_map.is_null() {
            let text = CStr::from_ptr(opt.hop_map).to_bytes();
            if text.len() != 20 {
                return false;
            }
            for (out, pair) in cfg
                .indication
                .hop_map
                .iter_mut()
                .zip(text.as_chunks::<2>().0)
            {
                let byte = [pair[0], pair[1], 0];
                let mut end = ptr::null_mut();
                let n = os::strtoull(byte.as_ptr().cast(), &mut end, 16);
                if end != byte.as_ptr().add(2).cast_mut().cast() || n > 255 {
                    return false;
                }
                *out = n as u8;
            }
        }
        if a::sle_access_profile_build(
            &raw mut (*g).peer,
            &cfg,
            (*g).request.as_mut_ptr(),
            (*g).request.len() as _,
        ) != 0
        {
            return false;
        }
        if a::pl_g_probe.count != 0 {
            (*g).aux_probe = &raw mut a::pl_g_probe;
        }
        (&mut (*p).marker)[..5].copy_from_slice(b"SGCAL");
        (&mut (*p).marker)[5..11].copy_from_slice(&opt.local);
        let nonce = sle_iio_now_ns() as u64 ^ os::getpid() as u64;
        (&mut (*p).marker)[11..].copy_from_slice(&nonce.to_le_bytes()[..5]);
        (*g).cfg = a::sle_ll_g_cfg {
            connect_seconds: opt.connect_seconds,
            backend: opt.backend,
            event0_only: i32::from(opt.event0_only != 0 || opt.events == 1),
            witness_diag: opt.witness_diag,
        };
        a::pl_g_install_services(p);
        true
    }
}

pub(super) unsafe fn validate(p: *mut a::pl_g_app, opt: &a::pl_g_options) -> bool {
    unsafe {
        let txi = &raw const (*p).g.peer.txi;
        let check = (&raw mut CHECK).cast::<a::sle_link_t>();
        if !opt.param_update.is_null() {
            let mut sched = a::sle_conn_sched_t::default();
            let mut update = a::sle_param_update_t::default();
            let req = a::sle_param_req_t {
                period_min: opt.param_period as u16,
                period_max: opt.param_period as u16,
                latency_groups: if opt.param_latency < 0 {
                    (*txi).latency_groups
                } else {
                    opt.param_latency as u16
                },
                timeout_10ms: if opt.param_timeout < 0 {
                    (*txi).timeout_10ms
                } else {
                    opt.param_timeout as u16
                },
                ref_slot: (*txi).base_slot,
                offsets: [u16::MAX; 6],
                ..Default::default()
            };
            if a::sle_conn_sched_init(&mut sched, 0, txi) != 0 {
                return false;
            }
            a::sle_link_init(
                check,
                a::sle_link_role_t_SLE_LINK_ROLE_G,
                &sched,
                (*txi).first_crc_init,
            );
            if a::sle_link_set_reply_profile_backend(check, txi, opt.backend) != 0
                || a::sle_link_param_choose(check, &req, opt.param_k as _, &mut update) != 0
            {
                os::fprintf(
                    os::stderr,
                    c"param update unsupported by profile\n".as_ptr(),
                );
                return false;
            }
        }
        if !opt.hopmap_update.is_null() {
            let mut sched = a::sle_conn_sched_t::default();
            let mut map = [0; 10];
            let mut instant = 0;
            if a::sle_conn_sched_init(&mut sched, 0, txi) != 0 {
                return false;
            }
            a::sle_link_init(
                check,
                a::sle_link_role_t_SLE_LINK_ROLE_G,
                &sched,
                (*txi).first_crc_init,
            );
            if a::sle_link_set_reply_profile_backend(check, txi, opt.backend) != 0
                || a::pl_g_hopmap_select(check, map.as_mut_ptr(), &mut instant) != 0
                || a::sle_link_hopmap_update(check, map.as_ptr(), instant) != 0
            {
                os::fprintf(
                    os::stderr,
                    c"hopmap update unsupported by profile\n".as_ptr(),
                );
                return false;
            }
            let span = a::SLE_PARAM_INSTANT_GROUPS as i32;
            if !opt.param_update.is_null()
                && (opt.param_negotiated != 0
                    || (opt.hopmap_k <= opt.param_k + span + 1
                        && opt.param_k <= opt.hopmap_k + span))
            {
                os::fprintf(
                    os::stderr,
                    c"overlapping map/parameter update schedule\n".as_ptr(),
                );
                return false;
            }
        }
        if opt.ssap_mtu != 0 {
            let cfg = a::sle_g_ssap_cfg {
                mtu: opt.ssap_mtu as u16,
                write: opt.ssap_write,
                events: if w1(opt) { opt.events as u32 } else { 0 },
                every: opt.write_every as u32,
                write_len: opt.write_len as u32,
                records: (*p).writes,
            };
            if a::sle_g_ssap_init(&raw mut (*p).ssap, &cfg, Some(a::pl_g_ssap_log), p.cast()) != 0 {
                os::fprintf(os::stderr, c"ssap config\n".as_ptr());
                return false;
            }
        }
        true
    }
}
