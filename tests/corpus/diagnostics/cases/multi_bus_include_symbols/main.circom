pragma circom 2.2.0;
include "lib.circom";
template T() {
    signal input x;
    L() l;
    z <== x;
}
component main = T();
