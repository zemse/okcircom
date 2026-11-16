pragma circom 2.2.3;
function f(m) {
    y acc[m];
    return 0;
}
template T(m) {
    var a = f(m);
}
component main = T(2);
