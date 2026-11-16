pragma circom 2.2.3;
function f(a) { var v = parallel a; return v; }
template T() {
    signal input x;
    var v = f(1);
}
component main = T();
