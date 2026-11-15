pragma circom 2.0.0;
include "a.circom";
include "b.circom";
template A() {
    signal input a;
    signal output b;
    b <== a;
}
component main = A();
