pragma circom 2.0.0;
bus B(n);
template A() {
    signal input a;
    signal output b;
    b <== a;
}
component main = A();
