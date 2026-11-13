pragma circom 2.2.3;

function f(x) { return x; }
function f(x) { return x + 1; }

template T() {
    signal input a;
    signal output o;
    o <== a * f(2);
}

component main = T();
