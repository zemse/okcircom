pragma circom 2.2.3;

function f(x) {
    x === 1;
    return x;
}

template T() {
    signal input a;
    signal output o;
    o <== a * f(1);
}

component main = T();
