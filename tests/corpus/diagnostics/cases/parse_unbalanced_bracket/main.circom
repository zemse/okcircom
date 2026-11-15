pragma circom 2.0.0;
template A() {
    signal input a[2];
    signal output b;
    b <== a[0;
}
component main = A();
