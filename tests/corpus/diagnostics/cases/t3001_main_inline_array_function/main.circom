pragma circom 2.2.3;
function f(c) { return c[3]; }
template T(c) {
    signal input a;
    signal output o;
    o <== a * f(c);
}
component main {public [a]} = T([1, 2]);
