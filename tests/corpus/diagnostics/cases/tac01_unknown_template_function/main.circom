pragma circom 2.2.3;
template A() {
    signal input a;
    signal output b;
    b <== a;
}
template T() {
    signal input x;
    signal s <== F()(x);
}
function F() {
    return 1;
}
component main = T();
