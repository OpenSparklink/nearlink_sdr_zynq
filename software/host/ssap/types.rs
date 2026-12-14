// SPDX-License-Identifier: AGPL-3.0-only

//! C-layout SSAP values. Pointer fields borrow caller storage per sle_ssap.h.

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct Uuid {
    pub len: u8,
    pub bytes: [u8; 16],
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct ErrorRsp {
    pub req_msg_code: u8,
    pub err_handle: u16,
    pub error_code: u8,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct ExchangeInfo {
    pub mtu_present: u8,
    pub version_present: u8,
    pub ext_msg_ctrl: u8,
    pub reliable: u8,
    pub fragment_capable: u8,
    pub multi_processing: u8,
    pub mtu: u16,
    pub version: u16,
    pub ext: [u8; 4],
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct FindStructureReq {
    pub find_type: u32,
    pub item_type: u32,
    pub rsp_mode: u8,
    pub start_handle: u16,
    pub end_handle: u16,
    pub uuid: Uuid,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct FindStructureRsp {
    pub fragment: u8,
    pub item_type: u32,
    pub data: *const u8,
    pub data_len: usize,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct FindStructureItem {
    pub handle: u16,
    pub item_type: u8,
    pub descriptor_count: u8,
    pub uuid: Uuid,
    pub operation: u32,
    pub descriptor_types: *const u8,
    pub reference_start_handle: u16,
    pub reference_end_handle: u16,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct FindPropertyItem {
    pub handle: u16,
    pub uuid: Uuid,
    pub operation: u32,
    pub descriptor_count: u8,
    pub descriptor_types: *const u8,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct ReadItem {
    pub handle: u16,
    pub r#type: u8,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct ReadReq {
    pub fragment: u8,
    pub item: [ReadItem; 32],
    pub n_item: usize,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct ReadRspItem {
    pub success: u8,
    pub error_code: u16,
    pub length: u16,
    pub value: [u8; 256],
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct ReadRsp {
    pub fragment: u8,
    pub multi: u8,
    pub error: u8,
    pub item: [ReadRspItem; 8],
    pub n_item: usize,
    pub single_value: [u8; 256],
    pub single_len: u16,
    pub single_error_code: u16,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct ReadByUuidReq {
    pub uuid_type: u8,
    pub handle_start: u16,
    pub handle_end: u16,
    pub data_type: u8,
    pub uuid: Uuid,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct ReadByUuidRspItem {
    pub handle: u16,
    pub success: u8,
    pub length: u16,
    pub value: [u8; 256],
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct ReadByUuidRsp {
    pub fragment: u8,
    pub multi: u8,
    pub error: u8,
    pub item: [ReadByUuidRspItem; 8],
    pub n_item: usize,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct WriteItem {
    pub handle: u16,
    pub r#type: u8,
    pub value: *const u8,
    pub value_len: u16,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct Write {
    pub fragment: u8,
    pub multi: u8,
    pub oper: u8,
    pub recv: u8,
    pub verify: u8,
    pub item: WriteItem,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct WriteRsp {
    pub fragment: u8,
    pub result: u8,
    pub has_error_list: u8,
    pub error_count: u8,
    pub error_handle: [u16; 8],
    pub error_code: [u8; 8],
    pub has_echo: u8,
    pub echo: WriteItem,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct ValueItem {
    pub handle: u16,
    pub length: u16,
    pub value: *const u8,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct Value {
    pub fragment: u8,
    pub is_event: u8,
    pub item: ValueItem,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct ValueAck {
    pub fragment: u8,
    pub is_event: u8,
    pub result: u8,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct CallMethod {
    pub fragment: u8,
    pub handle: u16,
    pub param: [u8; 256],
    pub param_len: u16,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct CallMethodRsp {
    pub fragment: u8,
    pub result: [u8; 256],
    pub result_len: u16,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct ReassemCtx {
    pub buf: *mut u8,
    pub cap: usize,
    pub len: usize,
    pub op: u8,
    pub active: u8,
    pub mtu: u32,
}

impl Default for FindStructureRsp {
    fn default() -> Self {
        Self {
            fragment: Default::default(),
            item_type: Default::default(),
            data: core::ptr::null(),
            data_len: Default::default(),
        }
    }
}

impl Default for FindStructureItem {
    fn default() -> Self {
        Self {
            handle: Default::default(),
            item_type: Default::default(),
            descriptor_count: Default::default(),
            uuid: Default::default(),
            operation: Default::default(),
            descriptor_types: core::ptr::null(),
            reference_start_handle: Default::default(),
            reference_end_handle: Default::default(),
        }
    }
}

impl Default for FindPropertyItem {
    fn default() -> Self {
        Self {
            handle: Default::default(),
            uuid: Default::default(),
            operation: Default::default(),
            descriptor_count: Default::default(),
            descriptor_types: core::ptr::null(),
        }
    }
}

impl Default for ReadRspItem {
    fn default() -> Self {
        Self {
            success: Default::default(),
            error_code: Default::default(),
            length: Default::default(),
            value: [Default::default(); 256],
        }
    }
}

impl Default for ReadRsp {
    fn default() -> Self {
        Self {
            fragment: Default::default(),
            multi: Default::default(),
            error: Default::default(),
            item: [Default::default(); 8],
            n_item: Default::default(),
            single_value: [Default::default(); 256],
            single_len: Default::default(),
            single_error_code: Default::default(),
        }
    }
}

impl Default for ReadByUuidRspItem {
    fn default() -> Self {
        Self {
            handle: Default::default(),
            success: Default::default(),
            length: Default::default(),
            value: [Default::default(); 256],
        }
    }
}

impl Default for WriteItem {
    fn default() -> Self {
        Self {
            handle: Default::default(),
            r#type: Default::default(),
            value: core::ptr::null(),
            value_len: Default::default(),
        }
    }
}

impl Default for ValueItem {
    fn default() -> Self {
        Self {
            handle: Default::default(),
            length: Default::default(),
            value: core::ptr::null(),
        }
    }
}

impl Default for CallMethod {
    fn default() -> Self {
        Self {
            fragment: Default::default(),
            handle: Default::default(),
            param: [Default::default(); 256],
            param_len: Default::default(),
        }
    }
}

impl Default for CallMethodRsp {
    fn default() -> Self {
        Self {
            fragment: Default::default(),
            result: [Default::default(); 256],
            result_len: Default::default(),
        }
    }
}

impl Default for ReassemCtx {
    fn default() -> Self {
        Self {
            buf: core::ptr::null_mut(),
            cap: Default::default(),
            len: Default::default(),
            op: Default::default(),
            active: Default::default(),
            mtu: Default::default(),
        }
    }
}
