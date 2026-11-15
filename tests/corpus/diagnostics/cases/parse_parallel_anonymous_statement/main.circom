pragma circom 2.0.0;
template B() {
    signal input x;
}
template A() {
    signal input a;
    parallel B()(a);
}
component main = A();
