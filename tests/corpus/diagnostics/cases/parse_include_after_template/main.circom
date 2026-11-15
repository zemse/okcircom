pragma circom 2.0.0;
template A() {
    signal input a;
    signal output b;
    b <== a;
}
include "lib.circom";
component main = A();
