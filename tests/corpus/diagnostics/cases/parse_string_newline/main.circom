pragma circom 2.0.0;
include "lib
.circom";
template A() {
    signal input a;
    signal output b;
    b <== a;
}
component main = A();
