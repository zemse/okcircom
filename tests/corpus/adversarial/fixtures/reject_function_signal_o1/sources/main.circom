pragma circom 2.2.3;

function f(x) {
    signal s;
    return x;
}

template T() {
    signal input a;
    signal output o;
    o <== a * f(2);
}

component main = T();
