pragma circom 2.2.3;
include "lib.circom";
template T() {
    signal input a;
    signal output o;
    component s = Sq();
    s.a <== a;
    o <== s.o;
}
component main = T();
