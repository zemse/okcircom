pragma circom 2.0.0;
template B() {
    signal input x;
    signal output y;
    y <== x;
}
template A() {
    signal input a;
    signal output b;
    b <== B()(x <== a, );
}
component main = A();
