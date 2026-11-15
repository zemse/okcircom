pragma circom 2.0.0;
function f() {
    return;
}
template A() {
    signal input a;
    signal output b;
    b <== a;
}
component main = A();
