pragma circom 2.0.0;
include "a" "b";
template A() {
    signal input a;
    signal output b;
    b <== a;
}
component main = A();
