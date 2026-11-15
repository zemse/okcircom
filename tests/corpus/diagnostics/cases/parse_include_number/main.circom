pragma circom 2.0.0;
include 3;
template A() {
    signal input a;
    signal output b;
    b <== a;
}
component main = A();
