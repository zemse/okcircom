template A() {
    signal input a;
    signal output b;
    b <== a;
}
pragma circom 2.0.0;
component main = A();
