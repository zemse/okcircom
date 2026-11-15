pragma circom 2.2.3;
include "lib.circom";
template T() {
    signal input a;
    signal output o;
    o <== a + tt;
}
component main = T();
