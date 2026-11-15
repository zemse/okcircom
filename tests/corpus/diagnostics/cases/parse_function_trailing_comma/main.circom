pragma circom 2.0.0;
function f(a, ) {
    return a;
}
template A() {
    signal input a;
    signal output b;
    b <== a;
}
component main = A();
