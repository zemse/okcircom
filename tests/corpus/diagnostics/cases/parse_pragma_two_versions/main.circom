pragma circom 2.0.0;
pragma circom 2.1.0;
template A() {
    signal input a;
    signal output b;
    b <== a;
}
component main = A();
