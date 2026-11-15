pragma circom 2.2.3;
function g(x) {
    log("in g", x);
    return x + 1;
}
template T(n) {
    signal input a;
    signal output o;
    log("n is", n, "and", -1);
    log(a);
    log();
    log("sum", g(n));
    o <== a * g(n);
}
component main = T(3);
