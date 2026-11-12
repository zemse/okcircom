pragma circom 2.2.3;

// Functions cannot call anonymous components.
template Mul() {
    signal input y;
    signal input x;
    signal output o;
    o <== x * y;
}

function f(a) {
    var b = Mul()(a, a);
    return b;
}
template T() {
    signal input a;
    signal output o;
    o <== a;
}

component main = T();
