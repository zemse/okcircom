pragma circom 2.0.0;
signal input a;
template A() {
    signal input a;
    signal output b;
    b <== a;
}
component main = A();
