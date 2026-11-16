pragma circom 2.2.3;
template Mytuple() {
    signal input a;
    signal output b;
    b <== a;
}
template T() {
    signal input x;
    signal s <== Mytuple()(c <== x);
}
component main = T();
