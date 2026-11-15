pragma circom 2.2.3;
include "bad.circom";
template T() {
    signal input a;
    signal output o;
    o <== a * a;
}
component main = T();
