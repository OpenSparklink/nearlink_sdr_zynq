/* SPDX-License-Identifier: AGPL-3.0-only */
/* C executable entry for the Rust finite probe. */
int sle_pl_probe_main(int argc, char *const *argv);
int main(int argc, char **argv) {
    return sle_pl_probe_main(argc, argv);
}
