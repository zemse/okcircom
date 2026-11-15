pragma circom 2.0.0;
template A() {
    signal input a;
    signal output b;
    b <== a c d e;
}
component main = A();
